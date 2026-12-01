defmodule Blitz.TestState.Git do
  @moduledoc false

  @spec metadata(String.t()) :: map()
  def metadata(root) do
    case represented_prefix(root) do
      nil ->
        %{repo?: false, commit: nil, tree: nil, dirty?: nil}

      prefix ->
        {commit, tree} = revisions(root)
        %{repo?: true, commit: commit, tree: tree, dirty?: dirty?(root, prefix)}
    end
  end

  defp revisions(root) do
    with value when is_binary(value) <- cmd(root, ["rev-parse", "HEAD", "HEAD^{tree}"]),
         [commit, tree] <- String.split(value, "\n") do
      {commit, tree}
    else
      _ -> {cmd(root, ["rev-parse", "HEAD"]), cmd(root, ["rev-parse", "HEAD^{tree}"])}
    end
  end

  @spec changed_files(String.t(), keyword()) :: {:ok, [String.t()]} | :unknown
  def changed_files(root, opts \\ []) do
    if is_binary(represented_prefix(root)) do
      base = Keyword.get(opts, :base)
      head = Keyword.get(opts, :head)

      groups =
        cond do
          base && head -> [diff_files(root, [base, head])]
          base -> [diff_files(root, [base, "HEAD"]) | working_tree_files(root)]
          true -> working_tree_files(root)
        end

      if :unknown in groups do
        :unknown
      else
        {:ok, groups |> List.flatten() |> reject_blitz_store() |> Enum.uniq() |> Enum.sort()}
      end
    else
      :unknown
    end
  end

  @spec repo_files(String.t()) :: {:ok, [String.t()]} | :unknown
  def repo_files(root) do
    case System.cmd(
           "git",
           ["-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        {:ok, output |> String.split(<<0>>, trim: true) |> reject_blitz_store() |> Enum.uniq()}

      _ ->
        :unknown
    end
  rescue
    ErlangError -> :unknown
  end

  # An ignored nested workspace is not represented by its ancestor's tree.
  # Exact filesystem evidence still works, but its clean commit is no hint.
  defp represented_prefix(root) do
    case cmd(root, ["rev-parse", "--show-prefix"]) do
      nil ->
        nil

      "" ->
        ""

      prefix ->
        if cmd(root, ["ls-files", "--cached", "-z", "--", "."]) not in [nil, ""],
          do: prefix
    end
  rescue
    ErlangError -> nil
  end

  defp dirty?(root, prefix) do
    # Porcelain -z returns repository-relative paths without quoting. Keep
    # enclosing changes conservative, but ignore this workspace's own store.
    store = Path.join(prefix, ".blitz")

    case System.cmd("git", ["-C", root, "status", "--porcelain", "-z", "--no-renames"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        output
        |> String.split(<<0>>, trim: true)
        |> Enum.any?(fn <<_status::binary-size(3), path::binary>> ->
          path != store and not String.starts_with?(path, store <> "/")
        end)

      _other ->
        nil
    end
  end

  defp working_tree_files(root) do
    [diff_files(root, ["HEAD"]), ls_files(root, ["--others", "--exclude-standard"])]
  end

  defp diff_files(root, args) do
    case System.cmd(
           "git",
           ["-C", root, "diff", "--relative", "--name-only", "--no-renames", "-z" | args],
           stderr_to_stdout: true
         ) do
      {output, 0} -> String.split(output, <<0>>, trim: true)
      _other -> :unknown
    end
  end

  defp ls_files(root, args) do
    case System.cmd("git", ["-C", root, "ls-files", "-z" | args], stderr_to_stdout: true) do
      {output, 0} -> String.split(output, <<0>>, trim: true)
      _other -> :unknown
    end
  end

  defp cmd(root, args) do
    case System.cmd("git", ["-C", root | args], stderr_to_stdout: true) do
      {output, 0} -> String.trim_trailing(output, "\n")
      _other -> nil
    end
  rescue
    ErlangError -> nil
  end

  defp reject_blitz_store(files) do
    Enum.reject(files, &blitz_store_path?/1)
  end

  defp blitz_store_path?(path) do
    path == ".blitz" or String.starts_with?(path, ".blitz/")
  end
end
