defmodule Blitz.TestState.Store do
  @moduledoc false

  alias Blitz.MixWorkspace
  alias Blitz.TestState.Hash

  @signature "Blitz current evidence\n"

  def new(root, opts) do
    root = MixWorkspace.canonical_path(root)
    directory = Keyword.get(opts, :store_dir, Path.join(root, ".blitz/evidence"))
    unless is_binary(directory) and directory != "", do: raise(ArgumentError, "invalid store_dir")
    directory = MixWorkspace.canonical_path(Path.expand(directory, root))

    if directory in ["/", root] or String.starts_with?(root, directory <> "/"),
      do:
        raise(
          ArgumentError,
          "evidence store must be a dedicated directory outside the workspace root or below it"
        )

    %{root: directory, workspace: root, owner: nil, marker: nil}
  end

  # One invocation owns the entire store, including revocations. No automatic
  # stale-owner recovery: the operator must establish that old children stopped.
  def with_owner(store, fun) do
    File.mkdir_p!(store.root)
    lock = lock_path(store)

    case File.mkdir(lock) do
      :ok ->
        :ok

      {:error, :eexist} ->
        raise RuntimeError,
              "Blitz evidence store busy: #{lock}; verify owner and child cleanup before manual recovery"

      {:error, reason} ->
        raise File.Error, reason: reason, action: "lock evidence store", path: lock
    end

    marker =
      "#{System.pid()} #{inspect(self())} #{Base.encode16(:crypto.strong_rand_bytes(16))}\n"

    try do
      initialize!(store)
      File.write!(Path.join(lock, "owner"), marker, [:exclusive])
    rescue
      error ->
        File.rm_rf!(lock)
        reraise error, __STACKTRACE__
    end

    owned = %{store | owner: self(), marker: marker}

    try do
      fun.(owned)
    after
      assert_owner!(owned)
      File.rm_rf!(lock)
    end
  end

  def busy?(store), do: File.exists?(lock_path(store))

  def current_pass(store, project, task) do
    if not recognized?(store) or not records_safe?(store) or
         (is_nil(store.owner) and busy?(store)) do
      nil
    else
      path = record_path(store, project, task)

      case File.lstat(path) do
        {:ok, %{type: :regular, size: 72}} ->
          case File.open(path, [:read, :binary], &IO.binread(&1, 73)) do
            {:ok, <<"passed ", digest::binary-size(64), "\n">>} ->
              if (store.owner != nil or not busy?(store)) and
                   Regex.match?(~r/\A[0-9a-f]{64}\z/, digest),
                 do: digest

            _ ->
              nil
          end

        _ ->
          nil
      end
    end
  end

  def revoke!(store, project, task) do
    assert_owner!(store)

    case File.rm(record_path(store, project, task)) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        raise File.Error,
          reason: reason,
          action: "revoke evidence",
          path: record_path(store, project, task)
    end
  end

  def revoke_all!(store) do
    assert_owner!(store)
    File.rm_rf!(records(store))
    :ok
  end

  def publish!(store, project, task, digest) do
    assert_owner!(store)
    path = record_path(store, project, task)
    File.mkdir_p!(Path.dirname(path))
    temporary = path <> ".tmp-" <> Base.encode16(:crypto.strong_rand_bytes(12))

    try do
      File.write!(temporary, "passed " <> digest <> "\n", [:exclusive])
      assert_owner!(store)
      File.rename!(temporary, path)
    after
      File.rm(temporary)
    end

    :ok
  end

  # Refuse to adopt arbitrary preexisting directories: revocation must never
  # recursively remove a consumer's unrelated files. An old store is not
  # migrated or automatically deleted.
  defp initialize!(store) do
    if recognized?(store) do
      unless records_safe?(store), do: raise(ArgumentError, "invalid evidence passes directory")
    else
      if File.ls!(store.root) != ["lock"],
        do: raise(ArgumentError, "evidence store must be empty or owned by Blitz: #{store.root}")

      File.write!(signature_path(store), @signature, [:exclusive])
    end
  end

  defp records_safe?(store) do
    case File.lstat(records(store)) do
      {:ok, %{type: :directory}} -> true
      {:error, :enoent} -> true
      _ -> false
    end
  end

  defp recognized?(store) do
    case File.lstat(signature_path(store)) do
      {:ok, %{type: :regular, size: size}} when size == byte_size(@signature) ->
        File.read(signature_path(store)) == {:ok, @signature}

      _ ->
        false
    end
  end

  defp signature_path(store), do: Path.join(store.root, ".blitz-evidence")

  defp assert_owner!(%{owner: owner, marker: marker} = store)
       when is_pid(owner) and is_binary(marker) do
    unless Process.alive?(owner) and
             File.read(Path.join(lock_path(store), "owner")) == {:ok, marker},
           do: raise(RuntimeError, "Blitz evidence owner is no longer active")

    :ok
  end

  defp assert_owner!(_), do: raise(ArgumentError, "evidence requires an active invocation owner")

  defp lock_path(store), do: Path.join(store.root, "lock")
  defp records(store), do: Path.join(store.root, "passes")

  defp record_path(store, project, task) do
    Path.join(records(store), Hash.digest({store.workspace, project, task}) <> ".pass")
  end
end
