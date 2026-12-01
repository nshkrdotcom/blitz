defmodule Blitz.TestState.Store do
  @moduledoc false

  alias Blitz.TestState.Hash

  @marker "blitz task state\n"
  defstruct [:root, retention: :compact]

  @type t :: %__MODULE__{root: String.t(), retention: :compact | :audit}

  def new(workspace_root, opts \\ []) do
    root = Keyword.get(opts, :store_dir) || Path.join(workspace_root, ".blitz/state")

    retention =
      case Keyword.get(opts, :retention, :compact) do
        value when value in [:compact, "compact"] -> :compact
        value when value in [:audit, "audit"] -> :audit
        value -> raise ArgumentError, "invalid retention: #{inspect(value)}"
      end

    %__MODULE__{root: Path.expand(root, workspace_root), retention: retention}
  end

  # One exact result index is authoritative. Neither a baseline nor a manifest
  # may turn a missing, malformed or revoked pass into successful coverage.
  def covered?(store, digest) do
    case read_record(store, digest) do
      %{
        "task_state_hash" => ^digest,
        "status" => "passed",
        "result_id" => id,
        "project_path" => project,
        "task" => task
      } ->
        valid_digest?(id) and is_binary(project) and is_binary(task)

      _ ->
        false
    end
  end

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
      |> then(&Map.put(&1, :result_id, Hash.hash("result", &1)))

    index = Map.take(record, [:task_state_hash, :project_path, :task, :status, :result_id])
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
    write_json!(manifest_path(store, digest), manifest)
    manifest
  end

  def passed_pipeline_manifest(store, digest) do
    if owned?(store) and valid_digest?(digest) do
      case read_json(manifest_path(store, digest)) do
        %{
          "pipeline_hash" => ^digest,
          "status" => "passed",
          "task_state_hashes" => hashes,
          "total_commands" => count
        }
        when is_list(hashes) and is_integer(count) and count >= 0 ->
          if Enum.all?(hashes, &covered?(store, &1)),
            do: {:ok, %{pipeline_hash: digest, total_commands: count, task_state_hashes: hashes}},
            else: :error

        _ ->
          :error
      end
    else
      :error
    end
  end

  # Keep exact historical coverage, including A -> B -> A. Compact mode has
  # no append stream to compact. Explicit pruning may remove unwanted states;
  # no ledger or manifest can resurrect them afterward.
  def prune!(store, opts \\ []) do
    ensure_store!(store)

    if store.retention == :compact do
      compact_audit!(store)

      if keep = opts[:keep_task_state_hashes] do
        keep = MapSet.new(keep)

        Enum.each(record_paths(store), fn path ->
          unless MapSet.member?(keep, Path.basename(path, ".json")), do: remove!(path)
        end)
      end

      # Remove unusable manifest hints, not valid historical pass records.
      keep_pipelines = if opts[:keep_pipeline_hashes], do: MapSet.new(opts[:keep_pipeline_hashes])

      Enum.each(Path.wildcard(Path.join(store.root, "manifests/*.json")), fn path ->
        digest = Path.basename(path, ".json")

        if (not is_nil(keep_pipelines) and not MapSet.member?(keep_pipelines, digest)) or
             passed_pipeline_manifest(store, digest) == :error,
           do: remove!(path)
      end)
    end

    :ok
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
