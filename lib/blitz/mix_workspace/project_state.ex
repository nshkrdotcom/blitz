defmodule Blitz.MixWorkspace.ProjectState do
  @moduledoc false

  alias Blitz.{Command, MixWorkspace, ProcessExecution}
  alias Blitz.MixWorkspace.DependencyState
  alias Blitz.TestState.{FileFingerprint, Hash}

  # Observe the actual ready command, not a stale pipeline-wide snapshot.
  # Discovery is automatic; explicit inputs extend rather than replace it.
  def snapshot(
        workspace,
        command,
        task,
        store,
        opts,
        project_paths,
        deadline \\ nil,
        diagnostics? \\ false
      ) do
    root = Path.expand(command.cd || File.cwd!())
    config = MixWorkspace.task_config(workspace, task)
    runner = Map.new(Keyword.get(opts, :runner, [])) |> Map.put_new(:emit_output?, true)
    command = %{command | env: ProcessExecution.child_env(command, runner), cd: root}
    env = effective_env(command)
    deadline = deadline || DependencyState.deadline(Map.get(runner, :timeout, :infinity))
    # A command that is a writer even with an empty alias set cannot reuse
    # evidence. Avoid discovery and input hashing on its actual run; an
    # explicit diagnostic plan can still show the full dependency graph.
    if not diagnostics? and semantics(command, config, task, []) == :writer do
      writer_snapshot(command, task, config, env)
    else
      discovery = DependencyState.observe_until(root, command, deadline)

      aliases =
        case discovery do
          {:ok, observation} -> observation.aliases
          :unknown -> :unknown
        end

      semantics = semantics(command, config, task, aliases)

      if semantics == :writer and not diagnostics? do
        writer_snapshot(command, task, config, env)
      else
        context = %{
          workspace: workspace,
          project_paths: project_paths,
          store: store,
          opts: opts,
          deadline: deadline
        }

        observed_snapshot(context, command, task, config, env, discovery, semantics)
      end
    end
  rescue
    _error in [ArgumentError, File.Error, ErlangError, FunctionClauseError, KeyError] ->
      %{
        hash: Hash.hash("unknown inputs", {command.id, task}),
        project_task_hash: nil,
        env_hash: nil,
        graph: %{},
        known?: false,
        materialized?: false,
        outputs?: false,
        reusable?: false,
        semantics: :writer
      }
  end

  defp writer_snapshot(command, task, config, env) do
    env_hash = Hash.hash("environment", environment_identity(command, config, env))

    %{
      hash:
        Hash.hash(
          "unverified writer",
          {command.id, task, command.command, command.args, command.cd, command.requires,
           env_hash}
        ),
      project_task_hash: nil,
      env_hash: env_hash,
      graph: %{},
      known?: false,
      materialized?: false,
      outputs?: outputs_present?(command, config),
      reusable?: false,
      semantics: :writer
    }
  end

  defp observed_snapshot(context, command, task, config, env, discovery, semantics) do
    root = command.cd

    profile =
      case semantics do
        {_, family} -> family
        :writer -> :unknown
      end

    configured =
      case discovery do
        {:ok, observed} -> observed.input_paths
        :unknown -> %{}
      end

    state = FileFingerprint.project(root, ".", context.store.root, configured)

    {profile_inputs, tooling_deps?} = tooling_inputs(command, profile, state, context.store)

    {dependency, graph, dependency_known?, materialized?} =
      dependencies(context, command, profile, state, discovery, tooling_deps?)

    inputs = additional_inputs(context.workspace, command, config, context.store)
    tools = toolchain(command, env)

    aggregate =
      aggregate_docs(
        context.workspace,
        command,
        profile,
        context.store,
        context.opts,
        context.project_paths
      )

    project_inputs = task_inputs(state, profile)

    identity = %{
      project: command.id,
      task: task,
      argv: [command.command | command.args],
      cwd: root,
      env: Hash.hash("environment", environment_identity(command, config, env)),
      requires: command.requires,
      required_outputs: config.required_outputs,
      semantics: {semantics, config.evidence, config.env_inputs},
      project_inputs: project_inputs,
      dependency_inputs: dependency,
      additional_inputs: inputs,
      tooling_inputs: profile_inputs,
      aggregate_docs: aggregate,
      tools: tools
    }

    %{
      hash: Hash.hash("task inputs", identity),
      project_task_hash:
        Hash.hash("project task", {project_inputs, dependency, inputs, profile_inputs, aggregate}),
      env_hash: identity.env,
      graph: graph,
      known?: known_snapshot?(state, dependency_known?, identity),
      materialized?: materialized?,
      outputs?: outputs_present?(command, config),
      reusable?: semantics != :writer and dependency != :unknown,
      semantics: semantics
    }
  end

  defp known_snapshot?(state, dependency_known?, identity) do
    state.known? and dependency_known? and known_inputs?(identity.additional_inputs) and
      known_inputs?(identity.aggregate_docs) and material_known?(identity.tooling_inputs) and
      identity.tools != :unknown
  end

  defp effective_env(command) do
    Enum.reduce(command.env, System.get_env(), fn
      {key, nil}, env -> Map.delete(env, key)
      {key, value}, env -> Map.put(env, key, value)
    end)
  end

  # Restrict inherited inputs only under an explicit task contract. All
  # explicit child overrides/removals and standard toolchain/loader settings
  # remain in identity, regardless of the optional inherited allowlist.
  defp environment_identity(_command, %{env_inputs: :all}, env), do: env

  defp environment_identity(command, %{env_inputs: {:except, names}}, env) do
    # An exclusion contract is easier to maintain than a complete allowlist.
    # Never allow it to remove explicit overrides or standard runtime inputs.
    selected = Map.keys(env) -- names
    scoped_environment(command, selected, env)
  end

  defp environment_identity(command, %{env_inputs: names}, env),
    do: scoped_environment(command, names, env)

  defp scoped_environment(command, names, env) do
    required =
      names ++
        Enum.map(command.env, &elem(&1, 0)) ++
        [
          "PATH",
          "PATHEXT",
          "HOME",
          "USERPROFILE",
          "SHELL",
          "LANG",
          "LANGUAGE",
          "LC_ALL",
          "TZ",
          "ERL_LIBS",
          "ERL_AFLAGS",
          "ERL_FLAGS",
          "ERL_ZFLAGS",
          "CC",
          "CXX",
          "CFLAGS",
          "CPPFLAGS",
          "LDFLAGS",
          "LIBRARY_PATH",
          "CPATH",
          "PKG_CONFIG_PATH",
          "MAKEFLAGS"
        ]

    present =
      Enum.filter(Map.keys(env), fn name ->
        name in required or
          String.starts_with?(
            name,
            [
              "MIX_",
              "HEX_",
              "ELIXIR_",
              "ERL_",
              "ERLANG_",
              "ASDF_",
              "REBAR_",
              "LC_",
              "LD_",
              "DYLD_"
            ]
          )
      end)

    # Include absent explicit/declared variables as nil so removal and empty
    # strings are distinct, and a newly present relevant variable invalidates.
    Map.new(Enum.uniq(required ++ present), &{&1, Map.get(env, &1)})
  end

  defp dependencies(_context, _command, _task, _state, :unknown, _),
    do: {:unknown, %{}, false, false}

  # Conventional local format/Credo tasks do not depend on all path sources.
  # Configured tooling may import code from those dependencies.
  defp dependencies(context, command, task, _state, {:ok, observed}, false)
       when task in [:format, :credo] do
    material = materialized_inputs(observed, task, context.store)

    {%{
       aliases: observed.aliases,
       declarations: observed.declarations,
       lock: observed.lock,
       materialized: material
     }, %{}, material_known?(material),
     materialized?(observed.declarations, observed, command, context.deadline)}
  end

  defp dependencies(context, command, task, state, {:ok, observed}, _tooling_deps?) do
    material = materialized_inputs(observed, task, context.store)
    first = {command.cd, command, {:ok, observed}, state, true}

    {nodes, graph, known?, declarations} =
      closure([first], {%{}, %{}, true, []}, task, context)

    # All path nodes share the consuming project's locked package resolution.
    materialized? =
      is_list(declarations) and materialized?(declarations, observed, command, context.deadline)

    policy = context.opts[:impact_policy] || []

    lock_identity =
      if task == :deps_get and Keyword.get(policy, :deps_get_lockfile_self_invalidation, false),
        do: observed.lock

    {%{
       nodes: nodes,
       materialized: material,
       aliases: observed.aliases,
       lock_identity: lock_identity
     }, graph, known? and material_known?(material), materialized?}
  end

  defp closure([], seen, _, _), do: seen

  defp closure([node | rest], {nodes, _, _, _} = seen, task, context) do
    {path, command, _, _, _} = node
    physical = MixWorkspace.canonical_path(path)
    store_root = MixWorkspace.canonical_path(context.store.root)

    if physical == store_root or String.starts_with?(physical, store_root <> "/"),
      do: raise(ArgumentError, "state directory contains a dependency project")

    key = {physical, List.keyfind(command.env, "MIX_ENV", 0)}

    if Map.has_key?(nodes, key) do
      closure(rest, seen, task, context)
    else
      {next, seen} = observe_node(node, key, seen, task, context)
      closure(next ++ rest, seen, task, context)
    end
  end

  defp observe_node(
         {path, command, discovery, initial_state, selected?},
         key,
         {nodes, graph, known?, declarations},
         task,
         context
       ) do
    root = context.workspace.root

    case discovery || DependencyState.observe_until(path, command, context.deadline) do
      {:ok, observed} ->
        children = for dep <- observed.declarations, dep.path, do: dep
        declarations = if is_list(declarations), do: observed.declarations ++ declarations

        state =
          initial_state ||
            FileFingerprint.project(path, ".", context.store.root, observed.input_paths)

        node = dependency_node(state, observed, task, selected?)
        project = Path.relative_to(path, root)
        edges = Enum.map(children, &Path.relative_to(&1.path, root))
        graph = Map.update(graph, project, edges, &Enum.uniq(&1 ++ edges))
        next = Enum.map(children, &dependency_command(&1, command, context))
        {next, {Map.put(nodes, key, node), graph, known? and state.known?, declarations}}

      :unknown ->
        {[], {Map.put(nodes, key, :unknown), graph, false, nil}}
    end
  end

  defp dependency_command(dep, command, context) do
    env = List.keystore(command.env, "MIX_ENV", 0, {"MIX_ENV", dep.env})
    selected? = Path.relative_to(dep.path, context.workspace.root) in context.project_paths
    {dep.path, %{command | cd: dep.path, env: env}, nil, nil, selected?}
  end

  defp dependency_node(state, observed, :deps_get, _selected?) do
    # deps.get produces lock/materialized outputs. Do not include their
    # contents in its declaration identity; check presence separately.
    {state.mix_exs_hash, state.config_hash, observed.declarations, observed.deps_path,
     observed.lockfile}
  end

  defp dependency_node(state, observed, _task, selected?) do
    {if(selected?, do: state.source_hash, else: state.files_hash), state.config_hash,
     state.mix_exs_hash, state.mix_lock_hash, observed.declarations, observed.lock,
     observed.deps_path, observed.lockfile}
  end

  defp materialized?(deps, resolution, command, deadline) do
    paths_present? =
      deps |> Enum.map(& &1.path) |> Enum.uniq() |> Enum.all?(&(is_nil(&1) or File.dir?(&1)))

    packages = Enum.filter(deps, &is_nil(&1.path))

    paths_present? and
      DependencyState.package_status(
        packages,
        resolution.lock,
        resolution.deps_path,
        command,
        deadline
      ) == :ready
  end

  defp materialized_inputs(_resolution, :deps_get, _store), do: []

  defp materialized_inputs(resolution, _task, store) do
    # One root resolution, one pass over each materialized locked checkout.
    # Lock entries for inactive dependencies can legitimately be absent.
    resolution.lock
    |> Map.keys()
    |> Enum.sort()
    |> Enum.map(fn name ->
      {name, FileFingerprint.path_state(Path.join(resolution.deps_path, name), store.root)}
    end)
  end

  defp material_known?(material),
    do: Enum.all?(material, fn {_, value} -> FileFingerprint.known?(value) end)

  defp task_inputs(state, :format),
    do: Map.take(state, [:format_hash, :config_hash, :mix_exs_hash])

  defp task_inputs(state, :compile),
    do: Map.take(state, [:source_hash, :config_hash, :mix_exs_hash, :mix_lock_hash])

  defp task_inputs(state, :test),
    do: Map.take(state, [:source_hash, :test_hash, :config_hash, :mix_exs_hash, :mix_lock_hash])

  defp task_inputs(state, :credo),
    do: Map.take(state, [:source_hash, :test_hash, :credo_hash, :config_hash, :mix_exs_hash])

  defp task_inputs(state, :dialyzer), do: task_inputs(state, :compile)

  defp task_inputs(state, :docs),
    do: Map.put(task_inputs(state, :compile), :docs_hash, state.docs_hash)

  defp task_inputs(state, :deps_get), do: Map.take(state, [:mix_exs_hash, :config_hash])
  defp task_inputs(state, _), do: Map.take(state, [:files_hash, :mix_exs_hash, :mix_lock_hash])

  defp tooling_inputs(command, :format, state, store) do
    path = Path.join(command.cd, ".formatter.exs")

    if Enum.any?(command.args, &String.starts_with?(&1, ["--dot-formatter", "--stdin-filename"])) do
      unknown_tooling(path)
    else
      case File.read(path) do
        {:error, :enoent} ->
          {glob_inputs(command.cd, formatter_args(command), state, store), false}

        {:ok, source} ->
          formatter_inputs(command, state, store, source)

        {:error, _} ->
          unknown_tooling(path)
      end
    end
  end

  defp tooling_inputs(command, :credo, state, store) do
    path = Path.join(command.cd, ".credo.exs")

    if Enum.any?(command.args, &String.starts_with?(&1, "--config-file")) do
      unknown_tooling(path)
    else
      case File.read(path) do
        {:error, :enoent} -> {[], false}
        {:ok, source} -> credo_inputs(command, state, store, source)
        {:error, _} -> unknown_tooling(path)
      end
    end
  end

  defp tooling_inputs(_, _, _, _), do: {[], false}

  defp unknown_tooling(path), do: {[{path, {:unknown, :tooling_inputs}}], true}

  defp formatter_inputs(command, state, store, source) do
    parsed = Code.string_to_quoted(source, emit_warnings: false)

    with {:ok, config} when is_list(config) <- parsed,
         true <- Keyword.keyword?(config),
         [] <- Keyword.get(config, :subdirectories, []),
         patterns when is_list(patterns) <- Keyword.get(config, :inputs, []),
         true <- Enum.all?(patterns, &is_binary/1) do
      inputs = glob_inputs(command.cd, patterns ++ formatter_args(command), state, store)
      {inputs, Keyword.has_key?(config, :plugins) or Keyword.has_key?(config, :import_deps)}
    else
      _ -> unknown_tooling(".formatter.exs")
    end
  end

  defp formatter_args(command) do
    if Path.basename(command.command) == "mix" do
      command.args |> Enum.drop(1) |> Enum.reject(&String.starts_with?(&1, "-"))
    else
      []
    end
  end

  # Read data-only Credo configurations without evaluating custom checks.
  # Module aliases are data here. Dynamic selectors remain unverified.
  defp credo_inputs(command, state, store, source) do
    with {:ok, ast} <- Code.string_to_quoted(source, emit_warnings: false),
         literal =
           Macro.prewalk(ast, fn
             {:__aliases__, _, parts} -> Enum.map_join(parts, ".", &to_string/1)
             node -> node
           end),
         true <- Macro.quoted_literal?(literal) do
      {_, patterns} =
        Macro.prewalk(literal, [], fn
          {key, values} = node, acc when key in [:included, :requires] and is_list(values) ->
            {node, values ++ acc}

          node, acc ->
            {node, acc}
        end)

      if Enum.all?(patterns, &is_binary/1),
        do: {glob_inputs(command.cd, patterns, state, store), true},
        else: unknown_tooling(".credo.exs")
    else
      _ -> unknown_tooling(".credo.exs")
    end
  end

  defp glob_inputs(root, patterns, state, store) do
    paths = glob_paths(root, patterns)

    inputs =
      Enum.map(paths, fn path ->
        relative = Path.relative_to(path, root)

        value =
          Map.get_lazy(state.entries, relative, fn ->
            FileFingerprint.path_state(path, store.root)
          end)

        {path, value}
      end)

    if paths == glob_paths(root, patterns),
      do: inputs,
      else: [{root, {:unknown, :tooling_inputs_changed}}]
  end

  defp glob_paths(root, patterns) do
    patterns
    |> Enum.flat_map(&Path.wildcard(Path.expand(&1, root), match_dot: true))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp additional_inputs(workspace, command, config, store) do
    paths =
      Enum.map(workspace.inputs, &Path.expand(&1, workspace.root)) ++
        Enum.map(config.inputs, &Path.expand(&1, command.cd))

    Enum.map(Enum.uniq(paths), fn path -> {path, FileFingerprint.path_state(path, store.root)} end)
  end

  defp known_inputs?(inputs) do
    Enum.all?(inputs, fn {_, value} -> FileFingerprint.known?(value) and value != :missing end)
  end

  defp aggregate_docs(workspace, command, :docs, store, opts, project_paths) do
    project = Path.relative_to(command.cd, workspace.root)

    if project in Keyword.get(opts[:impact_policy] || [], :aggregate_docs_projects, []) do
      Enum.map(project_paths, fn path ->
        state = FileFingerprint.project(workspace.root, path, store.root)
        {path, if(state.known?, do: state.docs_hash, else: {:unknown, :docs_inputs})}
      end)
    else
      []
    end
  end

  defp aggregate_docs(_, _, _, _, _, _), do: []

  defp toolchain(command, env) do
    names =
      if Path.basename(command.command) == "mix",
        do: [command.command, "elixir", "erl"],
        else: [command.command]

    names = if match?({:unix, _}, :os.type()), do: Enum.uniq(["/bin/sh" | names]), else: names
    paths = Enum.map(names, &ProcessExecution.resolve_executable(&1, command))

    if Enum.any?(paths, &is_nil/1) do
      :unknown
    else
      files = Enum.map(paths, &{&1, FileFingerprint.path_state(&1)})

      configs = toolchain_configs(command, env)

      if known_inputs?(files) and
           material_known?(configs),
         do: {System.version(), System.otp_release(), files, configs},
         else: :unknown
    end
  end

  defp toolchain_configs(command, env) do
    filename = Map.get(env, "ASDF_DEFAULT_TOOL_VERSIONS_FILENAME", ".tool-versions")
    paths = tool_versions(command.cd, filename)

    paths =
      case env["HOME"] do
        nil -> paths
        home -> [Path.join(home, ".tool-versions"), Path.join(home, ".asdfrc") | paths]
      end

    paths = if env["ASDF_CONFIG_FILE"], do: [env["ASDF_CONFIG_FILE"] | paths], else: paths
    Enum.map(Enum.uniq(paths), &{&1, FileFingerprint.path_state(&1)})
  end

  defp tool_versions(path, filename) do
    parent = Path.dirname(path)
    current = Path.join(path, filename)
    if parent == path, do: [current], else: [current | tool_versions(parent, filename)]
  end

  defp outputs_present?(command, config) do
    Command.missing_requirements(command) == [] and
      Enum.all?(config.required_outputs, &File.exists?(Path.expand(&1, command.cd)))
  end

  # The same classifier governs stage fencing and evidence reuse. A semantic
  # key by itself does not assert that a custom command is nonmutating.
  @families %{
    "deps.get" => :deps_get,
    "compile" => :compile,
    "test" => :test,
    "format" => :format,
    "credo" => :credo,
    "dialyzer" => :dialyzer,
    "docs" => :docs
  }

  def semantics(_command, %{read_only?: false}, _task, _aliases), do: :writer

  def semantics(command, config, task, aliases) do
    case {Path.basename(command.command), command.args} do
      {"mix", [name | args]} ->
        mix_semantics(name, args, config.read_only? == true, aliases)

      _ when config.read_only? == true and task == :deps_get ->
        {:acquisition, :deps_get}

      _ when config.read_only? == true ->
        {:validation, task}

      _ ->
        :writer
    end
  end

  defp mix_semantics("format", args, declared?, aliases) do
    if check_formatted?(args), do: mix_family("format", declared?, aliases), else: :writer
  end

  defp mix_semantics(name, _args, declared?, aliases), do: mix_family(name, declared?, aliases)

  defp mix_family(name, declared?, aliases) do
    family = @families[name]

    if declared? or (family != nil and is_list(aliases) and not overridden?(name, aliases)) do
      if family == :deps_get,
        do: {:acquisition, :deps_get},
        else: {:validation, family || :unknown}
    else
      :writer
    end
  end

  defp overridden?(name, aliases) do
    Enum.any?(aliases, fn alias_name ->
      alias_name == name or
        alias_name in ["loadpaths", "deps.loadpaths", "loadconfig", "app.config"] or
        (name in ["compile", "test", "credo", "dialyzer", "docs"] and
           (alias_name == "compile" or alias_name == "app.start" or
              String.starts_with?(alias_name, "compile.")))
    end)
  end

  def check_formatted?(args) do
    # Only the unambiguous read-only form is reusable. Conflicting flags,
    # positional option lookalikes, or a writer invocation are not evidence.
    before_separator = Enum.take_while(args, &(&1 != "--"))

    Enum.count(before_separator, &(&1 == "--check-formatted")) == 1 and
      not Enum.any?(
        args,
        &(&1 == "--no-check-formatted" or String.starts_with?(&1, "--check-formatted="))
      )
  end
end
