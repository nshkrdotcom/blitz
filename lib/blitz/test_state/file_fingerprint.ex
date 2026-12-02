defmodule Blitz.TestState.FileFingerprint do
  @moduledoc false

  alias Blitz.TestState.{Git, Hash}

  @conventional ~w(lib src include priv config test)
  @metadata ~w(.git .blitz)
  @generated @metadata ++ ~w(_build deps doc)

  # Read each source file once per observation; the task profiles share the
  # same content digests rather than rereading each file for every category.
  def project(root, project_path, store \\ nil, configured \\ %{}) do
    directory = Blitz.MixWorkspace.canonical_path(Path.expand(project_path, root))
    store = if store, do: Blitz.MixWorkspace.canonical_path(store)
    {files, listed?} = project_files(directory, store)
    entries = Map.new(files, &{&1, entry(Path.join(directory, &1))})

    entries =
      Map.put_new_lazy(entries, "mix.exs", fn -> entry(Path.join(directory, "mix.exs")) end)

    entries =
      Map.put_new_lazy(entries, "mix.lock", fn -> entry(Path.join(directory, "mix.lock")) end)

    {after_files, after_listed?} = project_files(directory, store)
    extra = configured_inputs(directory, store, configured)

    %{
      project_path: project_path,
      entries: entries,
      known?:
        listed? and after_listed? and files == after_files and
          Enum.all?(entries, fn {_, value} -> known?(value) end) and
          Enum.all?(Map.values(extra), fn paths -> Enum.all?(paths, &known?(elem(&1, 1))) end),
      files_hash: Hash.hash("project files", {hash_entries(entries, fn _ -> true end), extra}),
      source_hash: profile_hash(entries, &source_file?/1, extra["source"]),
      test_hash: profile_hash(entries, &test_file?/1, extra["test"]),
      docs_hash: profile_hash(entries, &docs_file?/1, extra["docs"]),
      format_hash: profile_hash(entries, &format_file?/1, extra["source"] ++ extra["test"]),
      credo_hash: profile_hash(entries, &credo_file?/1, extra["source"] ++ extra["test"]),
      config_hash: profile_hash(entries, &config_file?/1, extra["config"]),
      mix_exs_hash: Hash.hash("mix.exs", entries["mix.exs"]),
      mix_lock_hash: Hash.hash("mix.lock", entries["mix.lock"])
    }
  end

  defp configured_inputs(directory, store, configured) do
    defaults = %{
      "source" => ["lib", "src", "include"],
      "test" => ["test"],
      "config" => ["config/config.exs"],
      "docs" => []
    }

    Map.new(defaults, fn {profile, conventional} ->
      paths = Map.get(configured, profile, [])
      paths = if profile == "config", do: config_paths(paths, directory), else: paths
      conventional = Enum.map(conventional, &Path.expand(&1, directory))

      extra =
        paths
        |> Enum.map(&Path.expand(&1, directory))
        |> Enum.uniq()
        |> Enum.reject(&(&1 in conventional))
        |> Enum.sort()
        |> Enum.map(&{&1, path_state(&1, store)})

      {profile, extra}
    end)
  end

  defp config_paths(paths, directory) do
    Enum.map(paths, fn path ->
      expanded = Path.expand(path, directory)
      parent = Path.dirname(expanded)

      if String.starts_with?(parent, directory <> "/") and
           parent != Path.join(directory, "config"),
         do: parent,
         else: expanded
    end)
  end

  defp profile_hash(entries, predicate, extra),
    do: Hash.hash("profile", {hash_entries(entries, predicate), extra})

  # Explicit inputs and materialized dependencies may include generated
  # content. Only repository metadata is excluded in that case.
  def path_state(path, store \\ nil) do
    store = if store, do: Blitz.MixWorkspace.canonical_path(store)
    # Resolve the parent only, retaining the final symlink itself in identity.
    path = Path.expand(path)

    tree(
      Path.join(Blitz.MixWorkspace.canonical_path(Path.dirname(path)), Path.basename(path)),
      store
    )
  end

  def known?({:unknown, _}), do: false
  def known?(_), do: true

  defp project_files(directory, store) do
    case Git.repo_files(directory) do
      {:ok, files} ->
        candidates =
          Enum.reject(files, fn file ->
            excluded?(file) or inside?(Path.join(directory, file), store)
          end)

        nested = nested_projects(directory, candidates)

        files =
          candidates
          |> Enum.reject(&nested_project_file?(&1, nested))
          |> Enum.sort()

        # An ignored nested project may be invisible to an enclosing Git
        # repository. Observe its filesystem rather than hashing an empty list.
        if File.regular?(Path.join(directory, "mix.exs")) and "mix.exs" not in files,
          do: walk(directory, "", store),
          else: conventional_files(directory, store, files)

      :unknown ->
        walk(directory, "", store)
    end
  end

  # Git ignore rules do not define compiler/test inputs. Include ignored
  # files inside conventional input trees, including nested Mix fixtures.
  # Preserve Git selection and independent project boundaries elsewhere.
  defp conventional_files(root, store, files) do
    Enum.reduce(@conventional, {files, true}, fn
      dir, {acc, known?} ->
        path = Path.join(root, dir)

        case File.lstat(path) do
          {:ok, %{type: :directory}} ->
            {more, listed?} = walk_project_dir(root, dir, path, store)
            {more ++ acc, known? and listed?}

          {:ok, _} ->
            {[dir | acc], known?}

          {:error, :enoent} ->
            {acc, known?}

          {:error, _} ->
            {acc, false}
        end
    end)
    |> then(fn {paths, known?} ->
      configs = Enum.filter([".formatter.exs", ".credo.exs"], &File.exists?(Path.join(root, &1)))
      {Enum.sort(Enum.uniq(paths ++ configs)), known?}
    end)
  end

  defp walk(root, relative, store) do
    directory = Path.join(root, relative)

    case File.ls(directory) do
      {:ok, names} ->
        names
        |> Enum.reduce({[], true}, &walk_entry(&1, &2, root, relative, store))
        |> then(fn {files, known?} -> {Enum.sort(files), known?} end)

      {:error, _} ->
        {[], false}
    end
  end

  defp walk_entry(name, acc, _root, "", _store) when name in @generated, do: acc

  defp walk_entry(name, acc, _root, _relative, _store) when name in @metadata,
    do: acc

  defp walk_entry(name, {files, known?}, root, relative, store) do
    child = if relative == "", do: name, else: Path.join(relative, name)
    path = Path.join(root, child)

    if inside?(path, store) do
      {files, known?}
    else
      case File.lstat(path) do
        {:ok, %{type: :directory}} ->
          {nested, nested_known?} = walk_project_dir(root, child, path, store)
          {nested ++ files, known? and nested_known?}

        {:ok, _} ->
          {[child | files], known?}

        {:error, _} ->
          {files, false}
      end
    end
  end

  defp walk_project_dir(root, child, path, store) do
    if not conventional_input?(child) and File.regular?(Path.join(path, "mix.exs")),
      do: {[], true},
      else: walk(root, child, store)
  end

  defp tree(path, store) do
    if inside?(path, store) do
      {:unknown, :state_store_is_not_an_input}
    else
      case File.lstat(path) do
        {:ok, %{type: :directory}} -> directory_state(path, store)
        {:error, :enoent} -> :missing
        {:ok, _} -> entry(path)
        {:error, reason} -> {:unknown, reason}
      end
    end
  end

  defp directory_state(path, store) do
    with {:ok, names} <- File.ls(path),
         names = Enum.sort(names),
         entries = directory_entries(path, store, names),
         {:ok, after_names} <- File.ls(path),
         true <- names == Enum.sort(after_names) do
      directory_identity(entries)
    else
      _ -> {:unknown, :directory_changed_or_unreadable}
    end
  end

  defp directory_identity(entries) do
    if Enum.all?(entries, fn {_, value} -> known?(value) end),
      do: {:directory, Hash.hash("directory", entries)},
      else: {:unknown, :directory_input_unknown}
  end

  defp directory_entries(path, store, names) do
    for name <- names,
        name != ".git",
        child = Path.join(path, name),
        not inside?(child, store),
        do: {name, tree(child, store)}
  end

  defp entry(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %{type: :regular} = stat} -> file_state(path, stat)
      {:ok, %{type: :symlink} = link} -> symlink_state(path, link)
      {:error, :enoent} -> :missing
      {:error, reason} -> {:unknown, reason}
      _ -> {:unknown, :unsupported_file_type}
    end
  end

  defp symlink_state(path, link) do
    with {:ok, target} <- File.read_link(path),
         {:ok, %{type: :regular} = stat} <- File.stat(path, time: :posix),
         {:file, _, _} = value <- file_state(path, stat),
         {:ok, after_link} <- File.lstat(path, time: :posix),
         true <- stable_stat(link) == stable_stat(after_link),
         {:ok, ^target} <- File.read_link(path) do
      {:symlink, target, value}
    else
      _ -> {:unknown, :unsupported_or_changed_symlink}
    end
  end

  defp file_state(path, stat) do
    with {:ok, {:ok, digest}} <-
           File.open(path, [:read, :binary, :raw], fn io ->
             hash_chunks(io, :crypto.hash_init(:sha256))
           end),
         {:ok, after_stat} <- File.stat(path, time: :posix),
         true <- stable_stat(stat) == stable_stat(after_stat) do
      {:file, stat.mode, digest}
    else
      _ -> {:unknown, :file_changed_or_unreadable}
    end
  end

  defp hash_chunks(io, context) do
    case :file.read(io, 65_536) do
      {:ok, bytes} -> hash_chunks(io, :crypto.hash_update(context, bytes))
      :eof -> {:ok, :crypto.hash_final(context)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stable_stat(stat),
    do:
      Map.take(stat, [:type, :mode, :size, :mtime, :ctime, :inode, :major_device, :minor_device])

  defp hash_entries(entries, predicate) do
    entries
    |> Enum.filter(fn {path, _} -> predicate.(path) end)
    |> Enum.sort()
    |> then(&Hash.hash("files", &1))
  end

  defp inside?(_path, nil), do: false
  defp inside?(path, store), do: path == store or String.starts_with?(path, store <> "/")

  defp nested_projects(root, files) do
    files
    |> Enum.map(&Path.dirname/1)
    |> Enum.uniq()
    |> Enum.flat_map(&ancestor_dirs/1)
    |> Enum.uniq()
    |> Enum.filter(&File.regular?(Path.join([root, &1, "mix.exs"])))
    |> MapSet.new()
  end

  defp nested_project_file?(file, nested) do
    not conventional_input?(file) and
      Enum.any?(ancestor_dirs(Path.dirname(file)), &MapSet.member?(nested, &1))
  end

  defp ancestor_dirs("."), do: []
  defp ancestor_dirs(dir), do: dir |> Path.split() |> Enum.scan(&Path.join(&2, &1))
  defp conventional_input?(path), do: List.first(Path.split(path)) in @conventional

  # Match the filesystem walk: generated output roots belong to this project.
  # A similarly named directory inside an input tree may contain source files.
  defp excluded?(path) do
    [first | rest] = Path.split(path)
    first in @generated or Enum.any?(rest, &(&1 in @metadata))
  end

  defp source_file?(path),
    do:
      String.starts_with?(path, ["lib/", "src/", "include/", "priv/", "config/"]) or
        path == "mix.exs"

  defp test_file?(path), do: String.starts_with?(path, "test/")

  defp docs_file?(path),
    do: String.ends_with?(path, ".md") or String.starts_with?(path, ["guides/", "docs/"])

  defp format_file?(path), do: String.ends_with?(path, [".ex", ".exs", ".eex", ".heex", ".leex"])
  defp credo_file?(path), do: String.ends_with?(path, [".ex", ".exs"])

  defp config_file?(path),
    do: String.starts_with?(path, "config/") or path in [".formatter.exs", ".credo.exs"]
end
