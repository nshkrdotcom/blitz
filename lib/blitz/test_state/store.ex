defmodule Blitz.TestState.Store do
  @moduledoc false

  use GenServer

  alias Blitz.TestState.{Hash, Json}

  @index_schema "blitz-task-state-index-v2"
  @sequence_schema "blitz-publication-sequence-v2"
  @lease_schema "blitz-store-lease-v2"
  @index_limit 65_536
  @retained_states 8
  @identity_fields [:workspace_id, :project_path, :task, :task_state_hash, :command_hash]
  @index_fields @identity_fields ++
                  [
                    :schema,
                    :status,
                    :reusable,
                    :latest_result_id,
                    :updated_at,
                    :publication_sequence
                  ]
  @result_fields ~w(repo_commit repo_tree dirty workspace_state_hash project_state_hash
                   project_task_hash task_state_hash project_path task stage command args cwd cd
                   command_hash env_hash status exit_code exit_status failure_kind failure_reason
                   admission_reason duration_ms queue_wait_ms output_tail reusable reuse_reason
                   reason observation observations metadata started_at finished_at recorded_at)a
  @environment_fields ~w(env environment command_env effective_env effective_environment)

  defstruct [:root, :workspace_id, :lease, :token, :worker_token, retention: :compact]

  @type t :: %__MODULE__{
          root: String.t(),
          workspace_id: String.t(),
          retention: :compact | :audit,
          lease: pid() | nil,
          token: String.t() | nil,
          worker_token: reference() | nil
        }

  @spec new(String.t(), keyword()) :: t()
  def new(workspace_root, opts \\ []) do
    workspace_root = Path.expand(workspace_root)

    root =
      case Keyword.get(opts, :store_dir) do
        nil -> Path.join([workspace_root, ".blitz", "test_state_v2"])
        explicit when is_binary(explicit) and explicit != "" -> Path.join(explicit, "v2")
        _other -> raise ArgumentError, "store_dir must be a nonempty path"
      end

    %__MODULE__{
      root: Path.expand(root),
      workspace_id: Hash.hash("workspace_identity", workspace_root),
      retention: retention!(Keyword.get(opts, :retention, :compact))
    }
  end

  @spec with_lease(t(), (t() -> result), keyword()) :: result when result: term()
  def with_lease(store, fun, opts \\ [])

  def with_lease(%__MODULE__{lease: nil} = store, fun, opts) when is_function(fun, 1) do
    timeout = Keyword.get(opts, :timeout, 5_000)

    unless is_integer(timeout) and timeout >= 0,
      do: raise(ArgumentError, "store lease timeout must be a non-negative integer")

    token = :crypto.strong_rand_bytes(24) |> Base.encode16(case: :lower)
    acquire!(store, token, timeout)

    case GenServer.start(__MODULE__, {store, self(), token}) do
      {:ok, pid} ->
        leased = %{store | lease: pid, token: token}

        try do
          fun.(leased)
        after
          finish!(leased)
        end

      {:error, reason} ->
        release!(store, token)
        raise RuntimeError, "could not initialize Blitz store lease: #{inspect(reason)}"
    end
  end

  def with_lease(%__MODULE__{}, _fun, _opts),
    do: raise(ArgumentError, "a Blitz store lease cannot be nested")

  @spec with_worker(t(), (t() -> result)) :: result when result: term()
  def with_worker(%__MODULE__{} = store, fun) when is_function(fun, 1) do
    worker = authorize_worker(store, self())

    try do
      fun.(worker)
    after
      revoke_worker(store, worker)
    end
  end

  @spec authorize_worker(t(), pid()) :: t()
  def authorize_worker(%__MODULE__{} = store, pid) when is_pid(pid) do
    token = request!(store, {:authorize_worker, pid})
    %{store | worker_token: token}
  end

  @spec revoke_worker(t(), t() | pid()) :: :ok
  def revoke_worker(store, %__MODULE__{worker_token: token}),
    do: request!(store, {:revoke_worker, token})

  def revoke_worker(store, pid) when is_pid(pid),
    do: request!(store, {:revoke_worker, pid})

  @doc false
  def inspection(store, slot) do
    read_json(inspection_path(store, slot), 8 * 1024 * 1024)
  end

  @doc false
  def put_inspection!(store, slot, value) do
    request!(store, {:inspection, slot, value})
  end

  @doc false
  def clear_inspections!(store), do: request!(store, :clear_inspections)

  defp inspection_path(store, slot) do
    unless valid_hash?(slot), do: raise(ArgumentError, "invalid inspection slot")
    "sha256:" <> digest = slot
    Path.join([store.root, "inspection", digest <> ".json"])
  end

  @spec covered?(t(), map()) :: boolean()
  def covered?(store, expected) do
    case lookup(store, expected) do
      {:ok, %{status: "passed", reusable: true, latest_result_id: result_id}}
      when is_binary(result_id) ->
        true

      _other ->
        false
    end
  end

  @spec lookup(t(), map()) :: {:ok, map()} | {:error, term()}
  def lookup(%__MODULE__{} = store, expected) do
    with {:ok, identity} <- identity(store, expected) do
      if store.lease do
        request!(store, {:lookup, identity})
      else
        provisional_lookup(store, identity)
      end
    end
  end

  @spec pending!(t(), map()) :: map()
  def pending!(store, expected), do: request!(store, {:pending, identity!(store, expected)})

  @spec record!(t(), map()) :: map()
  def record!(store, record) when is_map(record), do: request!(store, {:record, record})

  @spec revoke_scope!(t(), :all | map() | [map()], term()) :: :ok
  def revoke_scope!(store, scope, reason \\ :unverified),
    do: request!(store, {:revoke_scope, scope, reason})

  @spec prune!(t(), keyword()) :: :ok
  def prune!(store, opts \\ [])

  def prune!(%__MODULE__{lease: nil} = store, opts),
    do: with_lease(store, fn leased -> prune!(leased, opts) end, opts)

  # Defer a live run's single pruning pass until teardown, including failure.
  def prune!(%__MODULE__{} = store, _opts), do: request!(store, :request_prune)

  @spec ensure_store!(t()) :: :ok
  def ensure_store!(store), do: request!(store, :assert_lease)

  @spec metrics(t()) :: map()
  def metrics(store), do: request!(store, :metrics)

  @spec index_path(t(), String.t()) :: String.t()
  def index_path(store, hash) do
    unless valid_hash?(hash), do: raise(ArgumentError, "invalid Blitz task state hash")
    "sha256:" <> digest = hash
    Path.join([store.root, "indexes", "by_task_state", "sha256_" <> digest <> ".json"])
  end

  @impl GenServer
  def init({store, owner, token}) do
    state = %{
      store: store,
      owner: owner,
      owner_ref: Process.monitor(owner),
      token: token,
      workers: %{},
      cache: %{},
      inventory: nil,
      index_files: nil,
      sequence: 0,
      prune_requested?: false,
      metrics: %{index_reads: 0, index_writes: 0, index_scans: 0, prunes: 0}
    }

    try do
      {:ok, load_sequence!(state)}
    rescue
      error -> {:stop, Exception.message(error)}
    end
  end

  @impl GenServer
  def handle_call({token, capability, operation}, {caller, _ref}, state) do
    checkpoint(state)

    try do
      guard!(state, token, capability, caller)
      {value, next} = dispatch(operation, state, {token, capability, caller})
      {:reply, {:ok, value}, next}
    rescue
      error -> {:reply, {:raise, error, __STACKTRACE__}, checkpoint_state(state)}
    catch
      kind, reason -> {:reply, {:caught, kind, reason, __STACKTRACE__}, checkpoint_state(state)}
    after
      Process.delete({__MODULE__, :operation_state})
    end
  end

  @impl GenServer
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{owner_ref: ref} = state) do
    # Process crashes leave a marker for manual recovery; no automatic stealing.
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    workers = Map.reject(state.workers, fn {_token, worker} -> worker.ref == ref end)
    {:noreply, %{state | workers: workers}}
  end

  defp dispatch(:assert_lease, state, _access), do: {:ok, state}
  defp dispatch(:request_prune, state, _access), do: {:ok, %{state | prune_requested?: true}}
  defp dispatch(:metrics, state, _access), do: {state.metrics, state}

  defp dispatch({:authorize_worker, pid}, state, {_token, _capability, caller}) do
    unless caller == state.owner or caller == pid,
      do: raise(ArgumentError, "only the owner or the worker may authorize a store worker")

    unless Process.alive?(pid), do: raise(ArgumentError, "store worker is no longer alive")
    capability = make_ref()
    worker = %{pid: pid, ref: Process.monitor(pid)}
    {capability, %{state | workers: Map.put(state.workers, capability, worker)}}
  end

  defp dispatch({:revoke_worker, target}, state, {_token, _capability, caller}) do
    {removed, retained} =
      Enum.split_with(state.workers, fn {key, worker} ->
        (target == key or target == worker.pid) and
          (caller == state.owner or caller == worker.pid)
      end)

    Enum.each(removed, fn {_key, worker} -> Process.demonitor(worker.ref, [:flush]) end)
    {:ok, %{state | workers: Map.new(retained)}}
  end

  defp dispatch({:lookup, expected}, state, _access) do
    {result, state} = cached_lookup(state, expected.task_state_hash)
    {match_identity(result, expected), state}
  end

  defp dispatch({:inspection, slot, value}, state, access) do
    path = inspection_path(state.store, slot)
    atomic_write!(path, value, state, access, 0o600)
    {:ok, state}
  end

  defp dispatch(:clear_inspections, state, {token, capability, caller}) do
    guard!(state, token, capability, caller)
    File.rm_rf!(Path.join(state.store.root, "inspection"))
    {:ok, state}
  end

  defp dispatch({:pending, expected}, state, access),
    do: publish_index(state, pending_index(expected), access)

  defp dispatch({:record, raw_record}, state, access) do
    expected = record_identity!(state.store, raw_record)
    state = ensure_pending!(state, expected, access)
    record = normalize_record!(state.store, raw_record, expected)
    append_audit!(state, record, access)

    state =
      if expected.task_state_hash do
        {_index, state} = publish_index(state, terminal_index(expected, record), access)
        state
      else
        state
      end

    {record, state}
  end

  defp dispatch({:revoke_scope, scope, _reason}, state, access) do
    selectors = scope_selectors!(state.store, scope)
    state = inventory!(state)

    state =
      state.inventory
      |> Map.values()
      |> Enum.filter(&scope_match?(&1, selectors))
      |> Enum.sort_by(& &1.task_state_hash)
      |> Enum.reduce(state, fn record, acc ->
        revoked = %{record | status: "unverified", reusable: false, latest_result_id: nil}
        {_record, acc} = publish_index(acc, revoked, access)
        acc
      end)

    {:ok, state}
  end

  defp dispatch(:finish, state, access) do
    {_token, _capability, caller} = access

    unless caller == state.owner,
      do: raise(ArgumentError, "only the run owner may finish its lease")

    state =
      if state.prune_requested? or state.metrics.index_writes > 0,
        do: prune_indexes!(state, access),
        else: state

    {:ok, state}
  end

  defp request!(%__MODULE__{lease: pid} = store, operation) when is_pid(pid) do
    case GenServer.call(pid, {store.token, store.worker_token, operation}, :infinity) do
      {:ok, value} -> value
      {:raise, error, stacktrace} -> reraise error, stacktrace
      {:caught, kind, reason, stacktrace} -> :erlang.raise(kind, reason, stacktrace)
    end
  catch
    :exit, reason ->
      raise RuntimeError, "Blitz store lease is no longer active: #{inspect(reason)}"
  end

  defp request!(_store, _operation),
    do: raise(ArgumentError, "Blitz store writes require Store.with_lease/2")

  defp finish!(store) do
    request!(store, :finish)
  after
    if Process.alive?(store.lease), do: GenServer.stop(store.lease, :normal, :infinity)
    release!(store, store.token)
  end

  defp acquire!(store, token, timeout) do
    File.mkdir_p!(store.root)
    acquire_directory!(store, System.monotonic_time(:millisecond) + timeout)

    try do
      marker = %{
        schema: @lease_schema,
        token: token,
        run_id: token,
        node: Atom.to_string(node()),
        process: inspect(self()),
        os_pid: System.pid(),
        acquired_at: now()
      }

      File.write!(owner_path(store), Json.encode!(marker) <> "\n", [:exclusive])
    rescue
      error ->
        File.rmdir(lease_path(store))
        reraise error, __STACKTRACE__
    end
  end

  defp acquire_directory!(store, deadline) do
    case File.mkdir(lease_path(store)) do
      :ok ->
        :ok

      {:error, :eexist} ->
        wait_for_lease!(store, deadline)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "acquire store lease", path: store.root
    end
  end

  defp wait_for_lease!(store, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      raise RuntimeError,
            "Blitz evidence store is busy at #{store.root}. Another run holds .lease. " <>
              "Use a separate store_dir, or remove .lease manually only after verifying " <>
              "that no process is using this store. A stale lock is never stolen."
    end

    Process.sleep(min(100, remaining))
    acquire_directory!(store, deadline)
  end

  defp release!(store, token) do
    if marker_matches?(store, token) do
      File.rm!(owner_path(store))
      File.rmdir!(lease_path(store))
    else
      raise RuntimeError, "refusing to remove a Blitz store lease with a different owner token"
    end
  end

  defp guard!(state, token, capability, caller) do
    worker = Map.get(state.workers, capability)

    permitted? =
      caller == state.owner or is_nil(capability) or
        (not is_nil(worker) and worker.pid == caller)

    unless token == state.token and Process.alive?(state.owner) and Process.alive?(caller) and
             permitted? and marker_matches?(state.store, token) do
      raise RuntimeError,
            "Blitz store lease token, owner, or worker capability is no longer valid"
    end
  end

  defp marker_matches?(store, token) do
    case read_json(owner_path(store), @index_limit) do
      {:ok, %{"schema" => @lease_schema, "token" => ^token}} -> true
      _other -> false
    end
  end

  defp provisional_lookup(store, expected) do
    if lease_exists?(store) do
      {:error, :store_leased}
    else
      result = read_index(store, expected.task_state_hash)
      if lease_exists?(store), do: {:error, :store_leased}, else: match_identity(result, expected)
    end
  end

  defp lease_exists?(store) do
    case File.lstat(lease_path(store)) do
      {:error, :enoent} -> false
      _other -> true
    end
  end

  defp cached_lookup(state, hash) do
    case Map.fetch(state.cache, hash) do
      {:ok, result} ->
        {result, state}

      :error ->
        result = read_index(state.store, hash)
        state = %{bump(state, :index_reads) | cache: Map.put(state.cache, hash, result)}
        {result, state}
    end
  end

  defp match_identity({:ok, record}, expected) do
    if Enum.all?(@identity_fields, &(Map.fetch!(record, &1) == Map.fetch!(expected, &1))),
      do: {:ok, record},
      else: {:error, :identity_mismatch}
  end

  defp match_identity(error, _expected), do: error

  defp identity(store, value) when is_map(value) do
    expected = %{
      workspace_id: field(value, :workspace_id, store.workspace_id),
      project_path: field(value, :project_path),
      task: enum(field(value, :task)),
      task_state_hash: field(value, :task_state_hash),
      command_hash: field(value, :command_hash)
    }

    if expected.workspace_id == store.workspace_id and valid_identity?(expected),
      do: {:ok, expected},
      else: {:error, :invalid_identity}
  rescue
    ArgumentError -> {:error, :invalid_identity}
  end

  defp identity(_store, _value), do: {:error, :invalid_identity}

  defp identity!(store, value) do
    case identity(store, value) do
      {:ok, expected} -> expected
      {:error, _reason} -> raise ArgumentError, "invalid or incomplete Blitz evidence identity"
    end
  end

  defp record_identity!(store, record) do
    if is_nil(field(record, :task_state_hash)) do
      expected = %{
        workspace_id: field(record, :workspace_id, store.workspace_id),
        project_path: field(record, :project_path),
        task: enum(field(record, :task)),
        task_state_hash: nil,
        command_hash: field(record, :command_hash)
      }

      unless expected.workspace_id == store.workspace_id and text?(expected.project_path) and
               text?(expected.task) and
               (is_nil(expected.command_hash) or valid_hash?(expected.command_hash)),
             do: raise(ArgumentError, "invalid Blitz result identity")

      expected
    else
      identity!(store, record)
    end
  end

  defp valid_identity?(record) do
    valid_hash?(record.workspace_id) and valid_hash?(record.task_state_hash) and
      valid_hash?(record.command_hash) and text?(record.project_path) and text?(record.task)
  end

  defp valid_hash?("sha256:" <> digest) when byte_size(digest) == 64,
    do: Enum.all?(:binary.bin_to_list(digest), &(&1 in ?0..?9 or &1 in ?a..?f))

  defp valid_hash?(_value), do: false

  defp read_index(store, hash) do
    with {:ok, value} <- read_json(index_path(store, hash), @index_limit),
         {:ok, record} <- validate_index(value),
         true <- record.task_state_hash == hash do
      {:ok, record}
    else
      false -> {:error, :identity_mismatch}
      error -> error
    end
  end

  defp validate_index(value) when is_map(value) do
    record = Map.new(@index_fields, &{&1, Map.get(value, Atom.to_string(&1))})
    required = MapSet.new(@index_fields, &Atom.to_string/1)

    if MapSet.new(Map.keys(value)) == required and
         record.schema == @index_schema and valid_identity?(record) and
         is_integer(record.publication_sequence) and record.publication_sequence > 0 and
         timestamp?(record.updated_at) and valid_outcome?(record) do
      {:ok, record}
    else
      {:error, :invalid_index}
    end
  end

  defp validate_index(_value), do: {:error, :invalid_index}

  defp valid_outcome?(%{status: "passed", reusable: true, latest_result_id: id}),
    do: valid_hash?(id)

  defp valid_outcome?(%{status: "pending", reusable: false, latest_result_id: nil}), do: true

  defp valid_outcome?(%{status: "failed", reusable: false, latest_result_id: id}),
    do: valid_hash?(id)

  defp valid_outcome?(%{status: "unverified", reusable: false, latest_result_id: id}),
    do: is_nil(id) or valid_hash?(id)

  defp valid_outcome?(_record), do: false

  defp pending_index(expected) do
    Map.merge(expected, %{
      schema: @index_schema,
      status: "pending",
      reusable: false,
      latest_result_id: nil
    })
  end

  defp terminal_index(expected, record) do
    status =
      cond do
        record.status == "failed" -> "failed"
        record.reusable -> "passed"
        true -> "unverified"
      end

    Map.merge(expected, %{
      schema: @index_schema,
      status: status,
      reusable: record.reusable,
      latest_result_id: record.result_id
    })
  end

  defp ensure_pending!(state, %{task_state_hash: nil}, _access), do: state

  defp ensure_pending!(state, expected, access) do
    {current, state} = cached_lookup(state, expected.task_state_hash)

    if match?({:ok, %{status: "pending"}}, match_identity(current, expected)) do
      state
    else
      {_record, state} = publish_index(state, pending_index(expected), access)
      state
    end
  end

  defp publish_index(state, record, access) do
    sequence = state.sequence + 1

    atomic_write!(
      sequence_path(state.store),
      %{schema: @sequence_schema, value: sequence},
      state,
      access
    )

    state = checkpoint(%{state | sequence: sequence})
    record = Map.merge(record, %{publication_sequence: sequence, updated_at: now()})
    path = index_path(state.store, record.task_state_hash)
    atomic_write!(path, record, state, access)
    inventory = if state.inventory, do: Map.put(state.inventory, record.task_state_hash, record)
    files = if state.index_files, do: MapSet.put(state.index_files, path)

    state = %{
      state
      | cache: Map.put(state.cache, record.task_state_hash, {:ok, record}),
        inventory: inventory,
        index_files: files
    }

    {record, state |> bump(:index_writes) |> checkpoint()}
  end

  defp normalize_record!(store, raw, expected) do
    status = enum(field(raw, :status))
    reusable = field(raw, :reusable, false)

    unless status in ["passed", "failed", "unverified"] and is_boolean(reusable),
      do: raise(ArgumentError, "invalid Blitz result status or reusable flag")

    passed? =
      status == "passed" and field(raw, :exit_code, field(raw, :exit_status)) == 0 and
        is_nil(field(raw, :failure_kind))

    record = Map.new(@result_fields, &{&1, field(raw, &1)})

    record =
      record
      |> Map.merge(expected)
      |> Map.put(:schema, "blitz-result-v2")
      |> Map.put(:workspace_id, store.workspace_id)
      |> Map.put(:status, status)
      |> Map.put(:reusable, reusable and passed? and not is_nil(expected.task_state_hash))
      |> Map.put(:recorded_at, field(raw, :recorded_at, now()))
      |> Map.update!(:output_tail, fn tail ->
        Enum.map(tail || [], &Blitz.OutputBuffer.safe_text/1)
      end)
      |> Map.new(fn {key, value} -> {key, value |> without_environment() |> Json.normalize()} end)

    Map.put(record, :result_id, Hash.hash("result_id", {record, :crypto.strong_rand_bytes(16)}))
  end

  defp without_environment(value) when is_map(value) do
    value
    |> Enum.reject(fn {key, _item} -> enum(key) in @environment_fields end)
    |> Map.new(fn {key, item} -> {key, without_environment(item)} end)
  end

  defp without_environment(value) when is_list(value), do: Enum.map(value, &without_environment/1)

  defp without_environment(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&without_environment/1) |> List.to_tuple()

  defp without_environment(value), do: value

  defp append_audit!(%{store: %{retention: :compact}}, _record, _access), do: :ok

  defp append_audit!(state, record, {token, capability, caller}) do
    line = Json.encode!(record) <> "\n"
    guard!(state, token, capability, caller)
    File.write!(Path.join(state.store.root, "results.ndjson"), line, [:append])

    if text?(record.repo_commit) do
      directory = Path.join(state.store.root, "commits")
      File.mkdir_p!(directory)
      guard!(state, token, capability, caller)

      File.write!(Path.join(directory, commit_name(record.repo_commit) <> ".ndjson"), line, [
        :append
      ])
    end
  end

  defp commit_name(commit) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{1,128}\z/, commit),
      do: commit,
      else: :crypto.hash(:sha256, commit) |> Base.encode16(case: :lower)
  end

  defp load_sequence!(state) do
    case read_json(sequence_path(state.store), @index_limit) do
      {:ok, %{"schema" => @sequence_schema, "value" => value}}
      when is_integer(value) and value >= 0 ->
        %{state | sequence: value}

      _other ->
        {state, _maximum} = scan_indexes!(state)
        access = {state.token, nil, state.owner}

        atomic_write!(
          sequence_path(state.store),
          %{schema: @sequence_schema, value: state.sequence},
          state,
          access
        )

        state
    end
  end

  defp inventory!(%{inventory: inventory} = state) when is_map(inventory), do: state
  defp inventory!(state), do: state |> scan_indexes!() |> elem(0)

  defp scan_indexes!(state) do
    paths = index_files!(state.store)

    # The exclusive lease already protects validated lookups and publications.
    # Reuse only successful cached reads, while scanning every on-disk index
    # path to recover the sequence and detect conflicts across all records.
    cached =
      Map.new(
        for {hash, {:ok, record}} <- state.cache, do: {index_path(state.store, hash), record}
      )

    {entries, reads} =
      Enum.map_reduce(paths, 0, &scan_entry(&1, &2, cached, state.store))

    valid = for {_path, {:ok, record}} <- entries, do: record
    maximum = Enum.reduce(valid, state.sequence, &max(&1.publication_sequence, &2))
    frequencies = Enum.frequencies_by(valid, & &1.publication_sequence)
    duplicates = Enum.filter(valid, &(Map.fetch!(frequencies, &1.publication_sequence) > 1))
    unique = Enum.reject(valid, &(Map.fetch!(frequencies, &1.publication_sequence) > 1))
    cache = Map.new(state.cache, fn {hash, _value} -> {hash, {:error, :missing_index}} end)
    cache = Enum.reduce(unique, cache, &Map.put(&2, &1.task_state_hash, {:ok, &1}))

    cache =
      Enum.reduce(
        duplicates,
        cache,
        &Map.put(&2, &1.task_state_hash, {:error, :duplicate_sequence})
      )

    inventory = Map.new(unique, &{&1.task_state_hash, &1})

    state = %{
      state
      | inventory: inventory,
        cache: cache,
        index_files: MapSet.new(paths),
        sequence: maximum
    }

    state = update_in(state.metrics.index_reads, &(&1 + reads))
    {bump(state, :index_scans), maximum}
  end

  defp scan_entry(path, reads, cached, store) do
    case Map.fetch(cached, path) do
      {:ok, record} -> {{path, {:ok, record}}, reads}
      :error -> {{path, scan_index(path, store)}, reads + 1}
    end
  end

  defp scan_index(path, store) do
    case read_json(path, @index_limit) do
      {:ok, value} ->
        validate_file_index(value, path, store)

      {:error, {:file, reason}} when reason != :enoent ->
        raise File.Error, reason: reason, action: "recover evidence sequence", path: path

      error ->
        error
    end
  end

  defp validate_file_index(value, path, store) do
    with {:ok, record} <- validate_index(value),
         true <- index_path(store, record.task_state_hash) == path do
      {:ok, record}
    else
      false -> {:error, :identity_mismatch}
      error -> error
    end
  end

  defp prune_indexes!(%{store: %{retention: :audit}} = state, _access), do: state

  defp prune_indexes!(state, {token, capability, caller}) do
    state = inventory!(state)
    # Recovery and pruning cannot discard the persisted high-water mark, including
    # when duplicate or corrupt records are removed during this pass.
    atomic_write!(
      sequence_path(state.store),
      %{schema: @sequence_schema, value: state.sequence},
      state,
      {token, capability, caller}
    )

    keep =
      state.inventory
      |> Map.values()
      |> Enum.group_by(&{&1.workspace_id, &1.project_path, &1.task})
      |> Enum.flat_map(fn {_scope, records} ->
        records |> Enum.sort_by(& &1.publication_sequence, :desc) |> Enum.take(@retained_states)
      end)
      |> MapSet.new(&index_path(state.store, &1.task_state_hash))

    Enum.each(state.index_files, fn path ->
      unless MapSet.member?(keep, path) do
        guard!(state, token, capability, caller)
        File.rm!(path)
      end
    end)

    bump(state, :prunes)
  end

  defp index_files!(store) do
    directory = Path.join([store.root, "indexes", "by_task_state"])

    case File.ls(directory) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.sort()
        |> Enum.map(&Path.join(directory, &1))

      {:error, :enoent} ->
        []

      {:error, reason} ->
        raise File.Error, reason: reason, action: "list evidence indexes", path: directory
    end
  end

  defp scope_selectors!(_store, :all), do: :all

  defp scope_selectors!(store, scopes) when is_list(scopes),
    do: Enum.map(scopes, &scope_selector!(store, &1))

  defp scope_selectors!(store, scope) when is_map(scope), do: [scope_selector!(store, scope)]

  defp scope_selectors!(_store, _scope),
    do: raise(ArgumentError, "invalid evidence revocation scope")

  defp scope_selector!(store, scope) do
    fields = @identity_fields
    allowed = fields ++ Enum.map(fields, &Atom.to_string/1)

    unless Enum.all?(Map.keys(scope), &(&1 in allowed)),
      do: raise(ArgumentError, "unsupported evidence revocation scope field")

    selector =
      fields
      |> Enum.map(&{&1, enum(field(scope, &1))})
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Map.new()
      |> Map.put_new(:workspace_id, store.workspace_id)

    unless selector.workspace_id == store.workspace_id and valid_scope_fields?(selector),
      do: raise(ArgumentError, "invalid evidence revocation scope")

    selector
  end

  defp valid_scope_fields?(selector) do
    Enum.all?(selector, fn
      {field, value} when field in [:workspace_id, :task_state_hash, :command_hash] ->
        valid_hash?(value)

      {_field, value} ->
        text?(value)
    end)
  end

  defp scope_match?(_record, :all), do: true

  defp scope_match?(record, selectors) do
    Enum.any?(selectors, fn selector ->
      Enum.all?(selector, fn {key, value} -> Map.fetch!(record, key) == value end)
    end)
  end

  defp atomic_write!(path, value, state, {token, capability, caller}, mode \\ nil) do
    File.mkdir_p!(Path.dirname(path))
    suffix = :crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)
    temporary = path <> ".tmp." <> suffix

    try do
      bytes = Json.encode!(value) <> "\n"

      if mode do
        {:ok, :ok} =
          File.open(temporary, [:write, :binary, :exclusive], fn file ->
            File.chmod!(temporary, mode)
            :ok = IO.binwrite(file, bytes)
          end)
      else
        File.write!(temporary, bytes, [:exclusive])
      end

      guard!(state, token, capability, caller)
      File.rename!(temporary, path)
    after
      File.rm(temporary)
    end
  end

  defp read_json(path, limit) do
    with {:ok, stat} <- File.lstat(path),
         true <- stat.type == :regular and stat.size <= limit,
         {:ok, bytes} <- File.open(path, [:read, :binary], &IO.binread(&1, limit + 1)),
         true <- is_binary(bytes),
         true <- byte_size(bytes) <= limit do
      Json.decode(bytes)
    else
      false -> {:error, :invalid_file}
      {:error, reason} -> {:error, {:file, reason}}
    end
  end

  defp field(map, key, default \\ nil) do
    string = Atom.to_string(key)

    if Map.has_key?(map, key) and Map.has_key?(map, string),
      do: raise(ArgumentError, "ambiguous evidence record field")

    Map.get(map, key, Map.get(map, string, default))
  end

  # Keep durable updates in the owner process if a later operation raises. This
  # checkpoint is internal state only; authorization never uses caller dictionaries.
  defp checkpoint(state) do
    Process.put({__MODULE__, :operation_state}, state)
    state
  end

  defp checkpoint_state(default), do: Process.get({__MODULE__, :operation_state}, default)
  defp enum(value) when is_atom(value) and not is_nil(value), do: Atom.to_string(value)
  defp enum(value), do: value
  defp text?(value), do: is_binary(value) and value != "" and String.valid?(value)

  defp timestamp?(value) when is_binary(value),
    do: match?({:ok, _time, 0}, DateTime.from_iso8601(value))

  defp timestamp?(_value), do: false

  defp retention!(:compact), do: :compact
  defp retention!("compact"), do: :compact
  defp retention!(:audit), do: :audit
  defp retention!("audit"), do: :audit
  defp retention!(_value), do: raise(ArgumentError, "retention must be compact or audit")

  defp bump(state, key), do: update_in(state.metrics[key], &(&1 + 1))
  defp lease_path(store), do: Path.join(store.root, ".lease")
  defp owner_path(store), do: Path.join(lease_path(store), "owner.json")
  defp sequence_path(store), do: Path.join(store.root, "publication_sequence.json")
  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
