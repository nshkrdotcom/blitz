defmodule Blitz.TestState.Store do
  @moduledoc false

  alias Blitz.TestState.{FileFingerprint, Hash, Json, Probe}

  @schema "blitz-task-state-v3"
  @identity_fields [:workspace_id, :project_path, :task, :command_hash]
  @record_limit 65_536
  @inspection_limit 8 * 1024 * 1024

  defstruct [:root, :workspace_root, :workspace_id, :owner, :marker]

  @type t :: %__MODULE__{
          root: String.t(),
          workspace_root: String.t(),
          workspace_id: String.t(),
          owner: pid() | nil,
          marker: String.t() | nil
        }

  def new(workspace_root, opts \\ []) do
    if Keyword.has_key?(opts, :retention),
      do: raise(ArgumentError, "retention was removed; v3 has one current record per variant")

    workspace_root = canonical(workspace_root)

    root =
      case Keyword.get(opts, :store_dir) do
        nil -> Path.join([workspace_root, ".blitz", "test_state_v3"])
        explicit when is_binary(explicit) and explicit != "" -> Path.join(explicit, "v3")
        _ -> raise ArgumentError, "store_dir must be a nonempty path"
      end

    %__MODULE__{
      root: Path.expand(root),
      workspace_root: workspace_root,
      workspace_id: Hash.hash("workspace_identity", workspace_root)
    }
  end

  def with_owner(store, fun, opts \\ [])

  def with_owner(%__MODULE__{owner: nil} = store, fun, opts) when is_function(fun, 1) do
    timeout = Keyword.get(opts, :timeout, 5_000)

    unless is_integer(timeout) and timeout >= 0,
      do: raise(ArgumentError, "store owner timeout must be non-negative")

    File.mkdir_p!(store.root)
    acquire!(store, System.monotonic_time(:millisecond) + timeout)
    marker = Json.encode!(%{pid: System.pid(), owner: inspect(self()), nonce: unique()})

    try do
      atomic_write!(owner_path(store), marker)
    rescue
      error ->
        File.rm_rf!(owner_dir(store))
        reraise error, __STACKTRACE__
    end

    owned = %{store | owner: self(), marker: marker}

    try do
      fun.(owned)
    after
      assert_owner!(owned)
      File.rm_rf!(owner_dir(owned))
    end
  end

  def with_owner(%__MODULE__{}, _fun, _opts),
    do: raise(ArgumentError, "a Blitz store owner cannot be nested")

  defp acquire!(store, deadline) do
    case File.mkdir(owner_dir(store)) do
      :ok ->
        :ok

      {:error, :eexist} ->
        if System.monotonic_time(:millisecond) >= deadline do
          raise RuntimeError,
                "Blitz store busy: #{owner_dir(store)}; verify owner and child cleanup before manual recovery"
        end

        Process.sleep(25)
        acquire!(store, deadline)

      {:error, reason} ->
        raise File.Error,
          reason: reason,
          action: "acquire Blitz store owner",
          path: owner_dir(store)
    end
  end

  defp assert_owner!(%__MODULE__{owner: owner, marker: marker} = store)
       when owner == self() and is_binary(marker) do
    unless File.read(owner_path(store)) == {:ok, marker},
      do: raise(RuntimeError, "Blitz store owner marker changed")

    :ok
  end

  defp assert_owner!(_store),
    do: raise(ArgumentError, "only the invocation owner may publish Blitz state")

  def workspace_dir(store),
    do: Path.join([store.root, "workspaces", component(store.workspace_id)])

  def inspection_dir(store), do: Path.join(workspace_dir(store), "inspection")
  defp records_dir(store), do: Path.join(workspace_dir(store), "records")

  defp project_dir(store, project),
    do:
      Path.join(records_dir(store), component(Hash.hash("project", project_path(store, project))))

  defp task_dir(store, project, task),
    do: Path.join(project_dir(store, project), component(Hash.hash("task", to_string(task))))

  def record_path(store, expected) do
    identity = identity!(store, expected)

    Path.join(
      task_dir(store, identity.project_path, identity.task),
      component(identity.command_hash) <> ".json"
    )
  end

  def inspection(store, slot), do: read_json(inspection_path(store, slot), @inspection_limit)

  def put_inspection!(store, slot, value) do
    assert_owner!(store)
    atomic_write!(inspection_path(store, slot), Json.encode!(value))
    :ok
  end

  def clear_inspections!(store) do
    assert_owner!(store)
    File.rm_rf!(inspection_dir(store))
    :ok
  end

  defp inspection_path(store, slot),
    do: Path.join(inspection_dir(store), component(slot) <> ".json")

  def covered?(store, expected),
    do: match?({:ok, %{status: "passed", reusable: true}}, lookup(store, expected))

  def lookup(store, expected) do
    with {:ok, identity} <- identity(store, expected),
         false <- is_nil(store.owner) and File.exists?(owner_dir(store)),
         {:ok, record} <- read_json(record_path(store, identity), @record_limit),
         true <- valid_record?(record, identity),
         true <- record["task_state_hash"] == field(expected, :task_state_hash) do
      {:ok,
       %{
         status: record["status"],
         reusable: record["status"] == "passed",
         task_state_hash: record["task_state_hash"]
       }}
    else
      true -> {:error, :store_busy}
      false -> {:error, :record_mismatch}
      {:error, _reason} = error -> error
    end
  end

  def pending!(store, expected) do
    write_record!(store, expected, "pending", nil)
    :ok
  end

  def record!(store, record) do
    status =
      cond do
        field(record, :status) in ["failed", :failed] ->
          "failed"

        field(record, :status) == "passed" and field(record, :reusable) == true and
            field(record, :exit_code) == 0 ->
          "passed"

        true ->
          "pending"
      end

    write_record!(store, record, status, field(record, :exit_code))
    record
  end

  defp write_record!(store, expected, status, code) do
    assert_owner!(store)
    identity = identity!(store, expected)
    input = field(expected, :task_state_hash)

    unless (is_nil(input) or Hash.valid?(input)) and (status != "passed" or Hash.valid?(input)),
      do: raise(ArgumentError, "invalid current input hash")

    value =
      Map.merge(identity, %{
        schema: @schema,
        task_state_hash: input,
        status: status,
        exit_code: code
      })

    atomic_write!(record_path(store, identity), Json.encode!(value))
  end

  # Directory-directed removal only; no history inventory or sibling workspace scan.
  def revoke_scope!(store, scope) do
    assert_owner!(store)

    path =
      case scope do
        :all ->
          records_dir(store)

        %{project_path: project, task: task, command_hash: hash} ->
          record_path(store, %{project_path: project, task: task, command_hash: hash})

        %{project_path: project, task: task} ->
          task_dir(store, project, task)

        %{project_path: project} ->
          project_dir(store, project)
      end

    File.rm_rf!(path)
    :ok
  end

  defp valid_record?(record, identity) when is_map(record) do
    record["schema"] == @schema and
      Enum.all?(@identity_fields, &(record[Atom.to_string(&1)] == Map.fetch!(identity, &1))) and
      record["status"] in ["pending", "failed", "passed"] and
      (is_nil(record["task_state_hash"]) or Hash.valid?(record["task_state_hash"])) and
      (record["status"] != "passed" or
         (Hash.valid?(record["task_state_hash"]) and record["exit_code"] == 0))
  end

  defp valid_record?(_, _), do: false

  defp identity(store, record) do
    project = field(record, :project_path)
    task = field(record, :task)
    hash = field(record, :command_hash)
    workspace = field(record, :workspace_id) || store.workspace_id

    if workspace == store.workspace_id and is_binary(project) and project != "" and
         is_binary(task) and task != "" and Hash.valid?(hash) do
      {:ok,
       %{
         workspace_id: workspace,
         project_path: project_path(store, project),
         task: task,
         command_hash: hash
       }}
    else
      {:error, :invalid_identity}
    end
  end

  defp identity!(store, record) do
    case identity(store, record) do
      {:ok, value} -> value
      {:error, reason} -> raise ArgumentError, "invalid Blitz record identity: #{inspect(reason)}"
    end
  end

  defp field(record, key), do: Map.get(record, key, Map.get(record, Atom.to_string(key)))
  defp project_path(store, project), do: canonical(Path.expand(project, store.workspace_root))

  defp canonical(path) do
    case FileFingerprint.canonical_root(path) do
      {:ok, root} -> root
      _ -> Path.expand(path)
    end
  end

  defp component(hash) do
    unless Hash.valid?(hash), do: raise(ArgumentError, "invalid state path hash")
    "sha256:" <> digest = hash
    digest
  end

  defp owner_dir(store), do: Path.join(store.root, ".owner")
  defp owner_path(store), do: Path.join(owner_dir(store), "owner.json")
  defp unique, do: Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  defp atomic_write!(path, bytes) do
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> "." <> unique() <> ".tmp"

    try do
      File.write!(tmp, bytes, [:binary, :exclusive])
      File.chmod!(tmp, 0o600)
      File.rename!(tmp, path)
    after
      File.rm(tmp)
    end
  end

  defp read_json(path, limit) do
    case Probe.read(path, limit) do
      {:ok, bytes} -> Json.decode(bytes)
      {:unknown, reason} -> {:error, reason}
    end
  end
end
