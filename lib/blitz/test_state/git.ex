defmodule Blitz.TestState.Git do
  @moduledoc false

  alias Blitz.TestState.Probe

  @spec metadata(String.t(), keyword()) :: %{
          optional(:root) => String.t(),
          repo?: boolean() | nil,
          commit: String.t() | nil,
          tree: String.t() | nil,
          dirty?: boolean() | nil,
          status: :ok | :unknown,
          reason: term()
        }
  def metadata(root, opts \\ []) do
    case discovery(root, opts) do
      {:ok, :nonrepo} ->
        %{repo?: false, commit: nil, tree: nil, dirty?: nil, status: :ok, reason: nil}

      {:ok, {:repo, repository}} ->
        with {:ok, commit} <- run(root, ["rev-parse", "--verify", "HEAD"], opts),
             {:ok, tree} <- run(root, ["rev-parse", "--verify", "HEAD^{tree}"], opts),
             {:ok, status} <-
               run(
                 root,
                 ["status", "--porcelain=v1", "-z", "--untracked-files=all", "--", "."],
                 opts
               ),
             {:ok, paths} <- parse_status(status) do
          %{
            repo?: true,
            root: repository,
            commit: trim_final_newline(commit),
            tree: trim_final_newline(tree),
            dirty?: reject_excluded(relative_status(paths, repository, root), root, opts) != [],
            status: :ok,
            reason: nil
          }
        else
          {:unknown, reason} -> unknown_metadata(reason, true)
        end

      {:unknown, reason} ->
        unknown_metadata(reason, nil)
    end
  end

  @spec changed_files(String.t(), keyword()) :: {:ok, [String.t()]} | :unknown
  def changed_files(root, opts \\ []) do
    with {:ok, {:repo, _repository}} <- discovery(root, opts),
         {:ok, difference} <- selected_diff(root, opts),
         {:ok, unstaged} <- diff(root, ["HEAD"], opts),
         {:ok, staged} <- diff(root, ["--cached", "HEAD"], opts),
         {:ok, untracked} <-
           paths(root, ["ls-files", "-z", "--others", "--exclude-standard", "--", "."], opts) do
      {:ok, reject_excluded(difference ++ unstaged ++ staged ++ untracked, root, opts)}
    else
      _unknown -> :unknown
    end
  end

  @spec repo_files(String.t(), keyword()) :: {:ok, [String.t()]} | :unknown
  def repo_files(root, opts \\ []) do
    case files(root, opts) do
      {:ok, files} when is_list(files) -> {:ok, files}
      _unknown -> :unknown
    end
  end

  @spec files(String.t(), keyword()) :: {:ok, [String.t()]} | {:unknown, term()} | {:ok, :nonrepo}
  def files(root, opts \\ []) do
    root = Path.expand(root)

    case repository_presence(root) do
      {:ok, true} ->
        with {:ok, entries} <- inventory(root, opts),
             :ok <- validate_gitlinks(entries, root, opts) do
          {:ok, reject_excluded(Enum.map(entries, &elem(&1, 0)), root, opts)}
        end

      {:ok, false} ->
        {:ok, :nonrepo}

      {:unknown, _reason} = unknown ->
        unknown
    end
  end

  @spec discovery(String.t(), keyword()) ::
          {:ok, :nonrepo | {:repo, String.t()}} | {:unknown, term()}
  def discovery(root, opts \\ []) do
    root = Path.expand(root)

    observed(opts, :git_discovery, root, fn -> discover(root, opts) end)
  end

  # A cache belongs to one dependency observation, never to the run memo.
  # Invalidate it after evaluating arbitrary project code, even on failure.
  @doc false
  def reset_observation(opts) do
    if table = opts[:observation_cache] do
      :ets.match_delete(table, {{:git_discovery, :_, :_}, :_})
      :ets.match_delete(table, {{:git_inventory, :_, :_}, :_})
    end

    :ok
  end

  defp observed(opts, kind, root, fun) do
    case opts[:observation_cache] do
      nil ->
        fun.()

      table ->
        key = {kind, Path.expand(root), opts[:runner]}

        case :ets.lookup(table, key) do
          [{^key, value}] ->
            value

          [] ->
            value = fun.()
            :ets.insert(table, {key, value})
            value
        end
    end
  end

  defp inventory(root, opts) do
    observed(opts, :git_inventory, root, fn ->
      # Tags distinguish untracked names from staged index records, even
      # when a filename contains tabs or looks like an index record. An
      # absolute literal directory pathspec makes Git reject a worktree that
      # does not contain this root. We need no separate rev-parse for inventory.
      args = [
        "--literal-pathspecs",
        "ls-files",
        "-t",
        "--stage",
        "-z",
        "--cached",
        "--others",
        "--exclude-standard",
        "--",
        String.trim_trailing(root, "/") <> "/"
      ]

      with {:ok, bytes} <- run(root, args, opts), do: parse_inventory(bytes)
    end)
  end

  defp discover(root, opts) do
    with {:ok, expected?} <- repository_presence(root) do
      if expected?, do: discover_repository(root, opts), else: {:ok, :nonrepo}
    end
  end

  defp repository_presence(root) do
    case File.stat(root) do
      {:ok, %{type: :directory}} -> repository_marker?(root)
      {:error, reason} -> {:unknown, {:repository_root, reason}}
      {:ok, _stat} -> {:unknown, :repository_root_not_directory}
    end
  end

  defp discover_repository(root, opts) do
    case run(root, ["rev-parse", "--show-toplevel"], opts) do
      {:ok, path} when byte_size(path) > 1 -> validate_repository_root(path, root)
      {:unknown, _reason} = unknown -> unknown
      _other -> {:unknown, :malformed_repository_root}
    end
  end

  @spec parse_paths(binary()) :: {:ok, [String.t()]} | {:unknown, term()}
  def parse_paths(""), do: {:ok, []}

  def parse_paths(bytes) when is_binary(bytes) do
    if :binary.last(bytes) == 0 do
      paths = bytes |> :binary.split(<<0>>, [:global]) |> Enum.drop(-1)

      if Enum.all?(paths, &safe_relative?/1),
        do: {:ok, paths},
        else: {:unknown, :malformed_git_path}
    else
      {:unknown, :unterminated_git_paths}
    end
  end

  @spec parse_status(binary()) :: {:ok, [String.t()]} | {:unknown, term()}
  def parse_status(""), do: {:ok, []}

  def parse_status(bytes) do
    if :binary.last(bytes) == 0 do
      bytes |> :binary.split(<<0>>, [:global]) |> Enum.drop(-1) |> status_entries([])
    else
      {:unknown, :unterminated_git_status}
    end
  end

  defp status_entries([], files), do: {:ok, Enum.reverse(files)}

  defp status_entries([<<x, y, 32, path::binary>> | rest], files)
       when x in ~c" MADRCU?!" and y in ~c" MADRCU?!" do
    cond do
      not safe_relative?(path) -> {:unknown, :malformed_git_status}
      x in ~c"RC" or y in ~c"RC" -> renamed_status(rest, path, files)
      true -> status_entries(rest, [path | files])
    end
  end

  defp status_entries(_entries, _files), do: {:unknown, :malformed_git_status}

  defp renamed_status([source | rest], destination, files) do
    if safe_relative?(source),
      do: status_entries(rest, [source, destination | files]),
      else: {:unknown, :malformed_git_rename}
  end

  defp renamed_status(_rest, _path, _files), do: {:unknown, :malformed_git_rename}

  defp selected_diff(root, opts) do
    base = Keyword.get(opts, :base)
    head = Keyword.get(opts, :head)

    if Enum.all?([base, head], &(is_nil(&1) or valid_reference?(&1))) do
      selected_diff(root, base, head, opts)
    else
      {:unknown, :invalid_git_reference}
    end
  end

  defp selected_diff(root, base, head, opts) do
    case {base, head} do
      {nil, nil} -> {:ok, []}
      {nil, head} -> diff(root, ["HEAD", head], opts)
      {base, nil} -> diff(root, [base, "HEAD"], opts)
      {base, head} -> diff(root, [base, head], opts)
    end
  end

  defp diff(root, refs, opts) do
    if Enum.all?(
         refs,
         &((is_binary(&1) and &1 != "" and not String.starts_with?(&1, "-")) or &1 == "--cached")
       ) do
      paths(
        root,
        ["diff", "--name-only", "--relative", "-z", "--no-renames"] ++ refs ++ ["--", "."],
        opts
      )
    else
      {:unknown, :invalid_git_reference}
    end
  end

  defp paths(root, args, opts) do
    with {:ok, bytes} <- run(root, args, opts), do: parse_paths(bytes)
  end

  defp parse_inventory(""), do: {:ok, []}

  defp parse_inventory(bytes) do
    if :binary.last(bytes) == 0 do
      bytes
      |> :binary.split(<<0>>, [:global])
      |> Enum.drop(-1)
      |> Enum.reduce_while({:ok, []}, &inventory_entry/2)
    else
      {:unknown, :unterminated_git_index}
    end
  end

  defp inventory_entry(record, {:ok, entries}) do
    case parse_inventory_entry(record) do
      {:ok, entry} -> {:cont, {:ok, [entry | entries]}}
      {:unknown, _reason} = unknown -> {:halt, unknown}
    end
  end

  defp parse_inventory_entry("? " <> path) do
    if safe_relative?(path),
      do: {:ok, {path, :untracked}},
      else: {:unknown, :malformed_git_path}
  end

  defp parse_inventory_entry(<<tag, 32, record::binary>>) when tag in ~c"HSM" do
    with [header, path] <- :binary.split(record, <<9>>),
         [mode, object, stage] <- String.split(header, " "),
         true <- mode in ["100644", "100755", "120000", "160000"],
         true <- stage in ["0", "1", "2", "3"],
         true <- Regex.match?(~r/\A[0-9a-f]{40}(?:[0-9a-f]{24})?\z/, object),
         true <- safe_relative?(path) do
      if stage == "0" and tag != ?M,
        do: {:ok, {path, mode}},
        else: {:unknown, :unmerged_git_index}
    else
      _other -> {:unknown, :malformed_git_index}
    end
  end

  defp parse_inventory_entry(_record), do: {:unknown, :malformed_git_index}

  defp validate_gitlinks(entries, root, opts) do
    if Enum.any?(entries, fn {path, mode} ->
         mode == "160000" and not declared_gitlink?(root, path, opts)
       end),
       do: {:unknown, :undeclared_gitlink},
       else: :ok
  end

  defp declared_gitlink?(root, path, opts) do
    absolute = Path.expand(path, root)
    Enum.any?(Keyword.get(opts, :declared_roots, []), &(Path.expand(&1) == absolute))
  end

  defp run(root, args, opts) do
    if table = Keyword.get(opts, :counters),
      do: :ets.update_counter(table, :git_subprocesses, 1, {:git_subprocesses, 0})

    case Keyword.get(opts, :runner) do
      runner when is_function(runner, 2) ->
        runner.(root, args)

      nil ->
        case System.find_executable("git") do
          nil -> {:unknown, :git_unavailable}
          executable -> Probe.capture(executable, ["-C", root | args], root)
        end
    end
  end

  defp repository_marker?(root) do
    case File.lstat(Path.join(root, ".git")) do
      {:ok, _stat} -> {:ok, true}
      {:error, :enoent} -> ancestor_repository_marker(root)
      {:error, reason} -> {:unknown, {:repository_discovery, reason}}
    end
  end

  defp ancestor_repository_marker(root) do
    parent = Path.dirname(root)
    if root == parent, do: {:ok, false}, else: repository_marker?(parent)
  end

  defp reject_excluded(files, root, opts) do
    excluded = [Path.join(root, ".blitz") | List.wrap(Keyword.get(opts, :store_dir))]

    files
    |> Enum.reject(fn file ->
      path = Path.expand(file, root)
      Enum.any?(excluded, &within?(path, Path.expand(&1, root)))
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp within?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp safe_relative?(path) do
    path != "" and Path.type(path) == :relative and
      not Enum.any?(Path.split(path), &(&1 in ["..", "."]))
  end

  defp validate_repository_root(bytes, root) do
    path = trim_final_newline(bytes)

    if Path.type(path) == :absolute and not String.contains?(path, <<0>>) and
         within?(Path.expand(root), Path.expand(path)) and File.dir?(path),
       do: {:ok, {:repo, path}},
       else: {:unknown, :malformed_repository_root}
  end

  defp valid_reference?(reference),
    do: is_binary(reference) and reference != "" and not String.starts_with?(reference, "-")

  defp relative_status(paths, repository, root) do
    paths
    |> Enum.map(&Path.expand(&1, repository))
    |> Enum.filter(&within?(&1, Path.expand(root)))
    |> Enum.map(&Path.relative_to(&1, root))
  end

  defp trim_final_newline(bytes) do
    if String.ends_with?(bytes, "\n"),
      do: binary_part(bytes, 0, byte_size(bytes) - 1),
      else: bytes
  end

  defp unknown_metadata(reason, repo?) do
    %{repo?: repo?, commit: nil, tree: nil, dirty?: nil, status: :unknown, reason: reason}
  end
end
