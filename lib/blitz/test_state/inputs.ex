defmodule Blitz.TestState.Inputs do
  @moduledoc false

  alias Blitz.{Command, MixWorkspace, ProcessExecution}
  alias Blitz.TestState.Hash

  @generated ~w(.git .blitz _build deps doc)
  @workspace_files ~w(mix.exs mix.lock config .formatter.exs .credo.exs .tool-versions)

  # The explicit graph is a declaration, not an inferred
  # view of arbitrary Mix code. A missing node means unknown, never empty.
  def context(workspace, store) do
    %{workspace: workspace, projects: MixWorkspace.project_paths(workspace), store: store.root}
  end

  defp resolve_graph(context) do
    root = context.workspace.root

    graph =
      Enum.reduce(context.workspace.dependencies, %{}, fn {node, deps}, graph ->
        node = canonical(node, root)
        deps = deps |> Enum.map(&canonical(&1, root)) |> Enum.uniq() |> Enum.sort()

        case Map.fetch(graph, node) do
          {:ok, ^deps} -> graph
          {:ok, _} -> raise ArgumentError, "conflicting dependency declarations for #{node}"
          :error -> Map.put(graph, node, deps)
        end
      end)

    roots = Enum.map(context.projects, &canonical(&1, root)) ++ Map.keys(graph)

    if Enum.any?(roots, &(&1 == context.store or String.starts_with?(&1, context.store <> "/"))),
      do: raise(ArgumentError, "evidence store cannot contain a project or dependency root")

    Map.merge(context, %{graph: graph, roots: Enum.uniq(roots)})
  end

  def snapshot(context, command, config, mapper_key) do
    context = resolve_graph(context)
    root = canonical(command.cd, context.workspace.root)
    env = effective_env(command)

    with {:ok, closure} <- closure(context.graph, [root], MapSet.new()),
         [] <- Command.missing_requirements(command),
         {:ok, projects} <- project_hashes(context, closure),
         {:ok, workspace} <- workspace_hashes(context),
         {:ok, extra} <- explicit_hashes(config.inputs, root, context.store),
         {:ok, tools} <- toolchain(command, env) do
      dependencies = Enum.map(closure, &{&1, Map.fetch!(context.graph, &1)})

      identity =
        {command.id, command.command, command.args, command.cd, env, command.requires,
         config.required_outputs, config.evidence, mapper_key}

      {:ok,
       Hash.digest(
         {:blitz_current_pass, identity, dependencies, projects, workspace, extra, tools}
       )}
    else
      missing when is_list(missing) -> {:unknown, {:missing_prerequisites, missing}}
      {:unknown, _} = unknown -> unknown
    end
  rescue
    error in [File.Error, ArgumentError, ErlangError] ->
      {:unknown, {:input_error, Exception.message(error)}}
  end

  def outputs_present?(command, config) do
    Enum.all?(config.required_outputs, fn path ->
      case File.lstat(Path.expand(path, command.cd)) do
        {:ok, %{type: type}} when type in [:regular, :directory] -> true
        _ -> false
      end
    end)
  end

  defp closure(_, [], seen), do: {:ok, seen |> MapSet.to_list() |> Enum.sort()}

  defp closure(graph, [root | rest], seen) do
    if MapSet.member?(seen, root) do
      closure(graph, rest, seen)
    else
      case Map.fetch(graph, root) do
        {:ok, deps} -> closure(graph, deps ++ rest, MapSet.put(seen, root))
        :error -> {:unknown, {:undeclared_dependency_node, root}}
      end
    end
  end

  defp project_hashes(context, closure) do
    collect(closure, fn root ->
      # Nested workspace projects have independent roots. They are hashed only
      # if declared in this closure, rather than accidentally included twice.
      excluded = MapSet.new([context.store | Enum.reject(context.roots, &(&1 == root))])

      with {:ok, digest} <- tree(root, excluded, true) do
        {:ok, {root, digest}}
      end
    end)
  end

  defp workspace_hashes(context) do
    root = MixWorkspace.canonical_path(context.workspace.root)
    excluded = MapSet.new([context.store])

    with {:ok, defaults} <-
           collect(@workspace_files, fn name ->
             optional_tree(Path.join(root, name), excluded)
           end),
         {:ok, extra} <- explicit_hashes(context.workspace.inputs, root, context.store) do
      {:ok, {defaults, extra}}
    end
  end

  defp explicit_hashes(paths, root, store) do
    collect(paths, fn path ->
      resolved = canonical(path, root)

      if resolved == store or String.starts_with?(resolved, store <> "/") do
        {:unknown, {:evidence_cannot_be_input, path}}
      else
        # Explicit roots may be under deps/_build/doc. Do not silently exclude
        # their contents; the declared path is the consumer's input contract.
        with {:ok, digest} <- tree(resolved, MapSet.new([store]), false) do
          {:ok, {path, resolved, digest}}
        end
      end
    end)
  end

  defp effective_env(command) do
    Enum.reduce(command.env, System.get_env(), fn
      {key, nil}, env -> Map.delete(env, key)
      {key, value}, env -> Map.put(env, key, value)
    end)
  end

  defp toolchain(command, env) do
    executable = ProcessExecution.resolve_executable(command.command, command)

    if executable do
      # No child VM or invocation of `mix`/`elixir` to identify it. Observe
      # executable bytes and conventional asdf selection files. The explicit
      # semantic key/inputs must cover any opaque shim or installation state.
      names = if Path.basename(command.command) == "mix", do: ~w(elixir erl asdf), else: []
      paths = [executable | Enum.map(names, &ProcessExecution.resolve_executable(&1, command))]
      paths = paths |> Enum.reject(&is_nil/1) |> Enum.uniq()
      name = Map.get(env, "ASDF_DEFAULT_TOOL_VERSIONS_FILENAME", ".tool-versions")
      selection = ancestor_files(command.cd, name) ++ home_files(env, command.cd, name)

      with {:ok, executables} <-
             collect(paths, fn path ->
               resolved = MixWorkspace.canonical_path(path)

               with {:ok, digest} <- tree(resolved, MapSet.new(), false) do
                 {:ok, {path, resolved, digest}}
               end
             end),
           {:ok, files} <- collect(Enum.uniq(selection), &optional_tree(&1, MapSet.new())) do
        {:ok, {System.version(), :erlang.system_info(:otp_release), executables, files}}
      end
    else
      {:unknown, :executable_unavailable}
    end
  end

  defp ancestor_files(path, name) do
    parent = Path.dirname(path)
    current = Path.join(path, name)
    if parent == path, do: [current], else: [current | ancestor_files(parent, name)]
  end

  defp home_files(env, cwd, name) do
    defaults =
      case env["HOME"] do
        nil ->
          []

        home ->
          home = Path.expand(home, cwd)
          [Path.join(home, name), Path.join(home, ".asdfrc")]
      end

    case env["ASDF_CONFIG_FILE"] do
      nil -> defaults
      path -> [Path.expand(path, cwd) | defaults]
    end
  end

  defp optional_tree(path, excluded) do
    resolved = MixWorkspace.canonical_path(path)

    case File.lstat(resolved) do
      {:error, :enoent} ->
        {:ok, {path, :missing}}

      _ ->
        with {:ok, digest} <- tree(resolved, excluded, false) do
          {:ok, {path, resolved, digest}}
        end
    end
  end

  defp tree(path, excluded, generated?) do
    case File.lstat(path, time: :posix) do
      {:ok, %{type: :regular} = stat} -> hash_file(path, stat)
      {:ok, %{type: :directory} = stat} -> hash_directory(path, stat, excluded, generated?)
      {:ok, %{type: type}} -> {:unknown, {:unsupported_input, path, type}}
      {:error, reason} -> {:unknown, {:unreadable_input, path, reason}}
    end
  end

  defp hash_directory(path, stat, excluded, generated?) do
    with {:ok, names} <- directory_names(path, excluded, generated?),
         {:ok, entries} <-
           collect(names, fn name ->
             with {:ok, digest} <- tree(Path.join(path, name), excluded, false) do
               {:ok, {name, digest}}
             end
           end),
         {:ok, ^names} <- directory_names(path, excluded, generated?) do
      {:ok, Hash.digest({:directory, stat.mode, entries})}
    else
      {:unknown, _} = unknown -> unknown
      _ -> {:unknown, {:directory_changed, path}}
    end
  end

  defp directory_names(path, excluded, generated?) do
    case File.ls(path) do
      {:ok, names} ->
        names =
          names
          |> Enum.reject(fn name ->
            MapSet.member?(excluded, Path.join(path, name)) or (generated? and name in @generated)
          end)
          |> Enum.sort()

        {:ok, names}

      {:error, reason} ->
        {:unknown, {:unreadable_directory, path, reason}}
    end
  end

  defp hash_file(path, stat) do
    with {:ok, {:ok, digest}} <-
           File.open(path, [:read, :binary, :raw], fn device ->
             hash_chunks(device, :crypto.hash_init(:sha256))
           end),
         {:ok, after_stat} <- File.lstat(path, time: :posix),
         true <- stable_stat(stat) == stable_stat(after_stat) do
      {:ok, Hash.digest({:file, stat.mode, digest})}
    else
      _ -> {:unknown, {:file_changed_or_unreadable, path}}
    end
  end

  defp hash_chunks(device, context) do
    case :file.read(device, 65_536) do
      {:ok, bytes} -> hash_chunks(device, :crypto.hash_update(context, bytes))
      :eof -> {:ok, :crypto.hash_final(context)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp stable_stat(stat),
    do:
      Map.take(stat, [:type, :mode, :size, :mtime, :ctime, :inode, :major_device, :minor_device])

  defp collect(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:unknown, _} = unknown -> {:halt, unknown}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      unknown -> unknown
    end
  end

  defp canonical(path, root), do: MixWorkspace.canonical_path(Path.expand(path, root))
end
