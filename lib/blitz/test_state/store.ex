defmodule Blitz.TestState.Store do
  @moduledoc false

  alias Blitz.TestState.Hash

  @marker "blitz task evidence\n"
  @keep_per_task 32
  @keep_manifests 64
  defstruct [
    :root,
    retention: :compact,
    keep_per_task: @keep_per_task,
    keep_manifests: @keep_manifests
  ]

  @type t :: %__MODULE__{
          root: String.t(),
          retention: :compact | :audit,
          keep_per_task: non_neg_integer() | :infinity,
          keep_manifests: non_neg_integer() | :infinity
        }

  def new(workspace_root, opts \\ []) do
    root = Keyword.get(opts, :store_dir) || Path.join(workspace_root, ".blitz/state")

    retention =
      case Keyword.get(opts, :retention, :compact) do
        value when value in [:compact, "compact"] -> :compact
        value when value in [:audit, "audit"] -> :audit
        value -> raise ArgumentError, "invalid retention: #{inspect(value)}"
      end

    %__MODULE__{
      root: Path.expand(root, workspace_root),
      retention: retention,
      keep_per_task: retention_limit!(opts, :keep_per_task, @keep_per_task),
      keep_manifests: retention_limit!(opts, :keep_manifests, @keep_manifests)
    }
  end

  # One exact result index is authoritative. Neither a baseline nor a manifest
  # may turn a missing, malformed or revoked pass into successful coverage.
  def covered?(store, digest), do: pass_record?(read_record(store, digest), digest)

  defp pass_record?(
         %{
           "task_state_hash" => digest,
           "status" => "passed",
           "result_id" => id,
           "project_path" => project,
           "task" => task,
           "recorded_at_us" => timestamp
         },
         expected
       )
       when digest == expected do
    valid_digest?(digest) and valid_digest?(id) and is_binary(project) and
      is_binary(task) and is_integer(timestamp)
  end

  defp pass_record?(_, _), do: false

  defp read_record(store, digest) do
    if owned?(store) and valid_digest?(digest), do: read_json(record_path(store, digest))
  end

  def append_result!(store, record) do
    ensure_store!(store)
    digest = Map.fetch!(record, :task_state_hash)
    unless valid_digest?(digest), do: raise(ArgumentError, "invalid task state digest")

    record =
      record
      |> Map.put(:recorded_at, now())
      |> Map.put(:recorded_at_us, System.system_time(:microsecond))
      |> then(&Map.put(&1, :result_id, Hash.hash("result", &1)))

    index =
      Map.take(record, [
        :task_state_hash,
        :project_path,
        :task,
        :status,
        :result_id,
        :recorded_at_us
      ])

    audit!(store, record)
    write_json!(record_path(store, digest), index)
    record
  end

  # Revoke before launch, not only after an unsuccessful result. A crash or
  # cancellation cannot leave a formerly passed state eligible for reuse.
  def revoke!(store, digest) do
    ensure_store!(store)
    if valid_digest?(digest), do: remove!(record_path(store, digest))
    :ok
  end

  def revoke_task!(store, project, task) do
    ensure_store!(store)
    task = to_string(task)

    Enum.each(record_paths(store), fn path ->
      case read_json(path) do
        %{"project_path" => ^project, "task" => ^task} -> remove!(path)
        _ -> :ok
      end
    end)
  end

  def with_lock(store, fun) do
    ensure_store!(store)
    lock = Path.join(store.root, "lock")

    case File.mkdir(lock) do
      :ok ->
        try do
          fun.()
        after
          File.rmdir!(lock)
        end

      {:error, :eexist} ->
        raise ArgumentError,
              "Blitz state is locked at #{lock}; remove a stale lock only after confirming no writer is active"

      {:error, reason} ->
        raise File.Error, reason: reason, action: "lock Blitz state", path: lock
    end
  end

  def ensure_store!(store) do
    File.mkdir_p!(store.root)

    unless owned?(store) do
      if File.ls!(store.root) != [],
        do: raise(ArgumentError, "refusing to adopt nonempty state directory #{store.root}")

      File.write!(marker_path(store), @marker, [:exclusive])
    end

    File.mkdir_p!(records(store))
    :ok
  end

  def write_clean_baseline!(store, baseline) do
    ensure_store!(store)
    baseline = Map.put(baseline, :status, "passed")
    write_json!(Path.join(store.root, "baseline.json"), baseline)
    baseline
  end

  def latest_clean_baseline(store, workspace_hash) do
    if owned?(store) do
      case read_json(Path.join(store.root, "baseline.json")) do
        %{"status" => "passed", "workspace_state_hash" => ^workspace_hash, "entries" => entries}
        when is_list(entries) ->
          {:ok, entries}

        _ ->
          :error
      end
    else
      :error
    end
  end

  def covered_by_baseline?(entries, project, task, digest) do
    task = to_string(task)

    Enum.any?(entries, fn
      %{"project_path" => ^project, "task" => ^task, "task_state_hash" => ^digest} -> true
      _ -> false
    end)
  end

  def write_pipeline_manifest!(store, %{pipeline_hash: digest} = manifest) do
    ensure_store!(store)
    unless valid_digest?(digest), do: raise(ArgumentError, "invalid pipeline digest")
    manifest = Map.put(manifest, :recorded_at_us, System.system_time(:microsecond))
    write_json!(manifest_path(store, digest), manifest)
    manifest
  end

  def pipeline_manifest(store, digest) do
    if owned?(store) and valid_digest?(digest) do
      case read_json(manifest_path(store, digest)) do
        %{
          "pipeline_hash" => ^digest,
          "status" => "passed",
          "task_state_hashes" => hashes,
          "total_commands" => count,
          "recorded_at_us" => timestamp
        }
        when is_list(hashes) and is_integer(count) and count >= 0 and is_integer(timestamp) ->
          if Enum.all?(hashes, &valid_digest?/1),
            do:
              {:ok,
               %{
                 pipeline_hash: digest,
                 total_commands: count,
                 task_state_hashes: hashes,
                 recorded_at_us: timestamp
               }},
            else: :error

        _ ->
          :error
      end
    else
      :error
    end
  end

  # Prune after mutations (including manifest publication), not on exact
  # read-only warm skips. Keep recent successful states per project/task,
  # so A -> B -> A remains useful within the configured history.
  # Nonpassing records are not reusable; their history belongs in audit mode.
  def prune!(store, opts \\ []) do
    per_task = retention_limit!(opts, :keep_per_task, store.keep_per_task)
    manifests = retention_limit!(opts, :keep_manifests, store.keep_manifests)
    keep_states = if opts[:keep_task_state_hashes], do: MapSet.new(opts[:keep_task_state_hashes])
    keep_pipelines = if opts[:keep_pipeline_hashes], do: MapSet.new(opts[:keep_pipeline_hashes])
    ensure_store!(store)
    compact_audit!(store)

    # Callers hold with_lock/2. This temporary set describes only valid
    # records surviving this maintenance operation, after successful deletes.
    # Execution-time coverage continues to read the authoritative disk record.
    retained =
      record_paths(store)
      |> Enum.flat_map(&prunable_pass(&1, keep_states))
      |> Enum.group_by(fn {_, project, task, _} -> {project, task} end)
      |> Enum.reduce(MapSet.new(), fn {_, records}, retained ->
        {keep, discard} =
          records
          |> Enum.sort_by(fn {path, _, _, timestamp} -> {timestamp, path} end, :desc)
          |> split_retained(per_task)

        Enum.each(discard, fn {path, _, _, _} -> remove!(path) end)

        Enum.reduce(keep, retained, fn {path, _, _, _}, acc ->
          MapSet.put(acc, Path.basename(path, ".json"))
        end)
      end)

    Path.wildcard(Path.join(store.root, "manifests/*.json"))
    |> Enum.flat_map(&prunable_manifest(store, &1, keep_pipelines, retained))
    |> Enum.sort_by(fn {path, timestamp} -> {timestamp, path} end, :desc)
    |> split_retained(manifests)
    |> elem(1)
    |> Enum.each(fn {path, _} -> remove!(path) end)

    prune_baseline!(store, retained)
    :ok
  end

  defp retention_limit!(opts, key, default) do
    value = Keyword.get(opts, key, default)

    unless value == :infinity or (is_integer(value) and value >= 0),
      do: raise(ArgumentError, "#{key} must be a nonnegative integer or :infinity")

    value
  end

  defp split_retained(records, :infinity), do: {records, []}
  defp split_retained(records, limit), do: Enum.split(records, limit)

  defp prunable_pass(path, keep) do
    digest = Path.basename(path, ".json")

    record = read_json(path)

    if pass_record?(record, digest) and (is_nil(keep) or MapSet.member?(keep, digest)) do
      [{path, record["project_path"], record["task"], record["recorded_at_us"]}]
    else
      remove!(path)
      []
    end
  end

  defp prunable_manifest(store, path, keep, retained) do
    digest = Path.basename(path, ".json")

    case pipeline_manifest(store, digest) do
      {:ok, %{recorded_at_us: timestamp, task_state_hashes: hashes}} ->
        if (is_nil(keep) or MapSet.member?(keep, digest)) and
             Enum.all?(hashes, &MapSet.member?(retained, &1)) do
          [{path, timestamp}]
        else
          remove!(path)
          []
        end

      :error ->
        remove!(path)
        []
    end
  end

  defp prune_baseline!(store, retained) do
    path = Path.join(store.root, "baseline.json")

    case read_json(path) do
      %{"status" => "passed", "entries" => entries} = baseline when is_list(entries) ->
        entries =
          Enum.filter(entries, fn
            %{"task_state_hash" => digest} -> MapSet.member?(retained, digest)
            _ -> false
          end)

        cond do
          entries == [] ->
            remove!(path)

          entries != baseline["entries"] ->
            write_json!(path, Map.put(baseline, "entries", entries))

          true ->
            :ok
        end

      _ ->
        remove!(path)
    end
  end

  def compact_audit!(%{retention: :compact} = store) do
    Enum.each(["results.ndjson", "commits", "output"], fn relative ->
      File.rm_rf!(Path.join(store.root, relative))
    end)
  end

  def compact_audit!(_store), do: :ok

  defp audit!(%{retention: :compact}, _), do: :ok

  defp audit!(store, record) do
    line = JSON.encode!(record) <> "\n"
    File.write!(Path.join(store.root, "results.ndjson"), line, [:append])

    if commit = Map.get(record, :repo_commit) do
      if is_binary(commit) and Regex.match?(~r/\A[0-9a-f]+\z/, commit) do
        path = Path.join([store.root, "commits", commit <> ".ndjson"])
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, line, [:append])
      end
    end
  end

  defp owned?(store), do: File.read(marker_path(store)) == {:ok, @marker}
  defp marker_path(store), do: Path.join(store.root, ".blitz-state")
  defp records(store), do: Path.join(store.root, "states")
  def empty?(store), do: record_paths(store) == []

  defp record_paths(store), do: Path.wildcard(Path.join(records(store), "*.json"))
  defp record_path(store, digest), do: Path.join(records(store), digest <> ".json")
  defp manifest_path(store, digest), do: Path.join([store.root, "manifests", digest <> ".json"])
  defp valid_digest?(digest), do: is_binary(digest) and Regex.match?(~r/\A[0-9a-f]{64}\z/, digest)

  defp read_json(path) do
    with {:ok, contents} <- File.read(path), {:ok, data} <- JSON.decode(contents), do: data
  rescue
    ArgumentError -> nil
  end

  defp write_json!(path, value) do
    File.mkdir_p!(Path.dirname(path))
    temp = path <> ".tmp-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    try do
      File.write!(temp, JSON.encode!(value) <> "\n", [:exclusive])
      File.rename!(temp, path)
    after
      File.rm(temp)
    end
  end

  defp remove!(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> raise File.Error, reason: reason, action: "remove", path: path
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
