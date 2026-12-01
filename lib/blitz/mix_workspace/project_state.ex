defmodule Blitz.MixWorkspace.ProjectState do
  @moduledoc false

  alias Blitz.{Command, MixWorkspace, ProcessExecution}
  alias Blitz.MixWorkspace.DependencyState
  alias Blitz.TestState.{FileFingerprint, Hash}

  # Observe the actual ready command, not a stale pipeline-wide snapshot.
  # Discovery is automatic; explicit inputs extend rather than replace it.
  def snapshot(workspace, command, task, store, opts, project_paths) do
    root = Path.expand(command.cd || workspace.root)
    config = MixWorkspace.task_config(workspace, task)
    runner = Map.new(Keyword.get(opts, :runner, [])) |> Map.put_new(:emit_output?, true)
    env = effective_env(command, runner)
    command = %{command | env: ProcessExecution.child_env(command, runner), cd: root}
    state = FileFingerprint.project(root, ".", store.root)

    {dependency, graph, dependency_known?, materialized?} =
      dependencies(workspace, command, task, store, state, project_paths, opts)

    inputs = additional_inputs(workspace, command, config, store)
    tools = toolchain(command, env)
    aggregate = aggregate_docs(workspace, command, task, store, opts)

    identity = %{
      project: command.id,
      task: task,
      argv: [command.command | command.args],
      cwd: root,
      env: Hash.hash("environment", env),
      requires: command.requires,
      required_outputs: config.required_outputs,
      semantics: config.evidence,
      project_inputs: task_inputs(state, task),
      dependency_inputs: dependency,
      additional_inputs: inputs,
      aggregate_docs: aggregate,
      tools: tools
    }

    known? =
      state.known? and dependency_known? and known_inputs?(inputs) and
        known_inputs?(aggregate) and tools != :unknown

    %{
      hash: Hash.hash("task inputs", identity),
      project_task_hash:
        Hash.hash("project task", {task_inputs(state, task), dependency, inputs, aggregate}),
      env_hash: identity.env,
      graph: graph,
      known?: known?,
      materialized?: materialized?,
      outputs?: outputs_present?(command, config),
      reusable?: reusable?(command, config, task, dependency)
    }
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
        reusable?: false
      }
  end

  defp effective_env(command, options) do
    Enum.reduce(ProcessExecution.child_env(command, options), System.get_env(), fn
      {key, nil}, env -> Map.delete(env, key)
      {key, value}, env -> Map.put(env, key, value)
    end)
  end

  defp dependencies(workspace, command, task, store, state, project_paths, opts) do
    # Format and Credo retain their released granular file profiles, while
    # still observing project declaration/alias information. Dependency-
    # sensitive tasks include the automatically discovered transitive closure.
    case DependencyState.observe(command.cd, command) do
      {:ok, observation} ->
        if task not in [:format, :credo] do
          material = materialized_inputs(observation, task, store)

          {nodes, graph, known?, materialized?} =
            closure(
              workspace,
              [{command.cd, command, {:ok, observation}, state, true}],
              %{},
              %{},
              true,
              true,
              observation,
              task,
              store,
              project_paths
            )

          lock_identity =
            if task == :deps_get and
                 Keyword.get(
                   opts[:impact_policy] || [],
                   :deps_get_lockfile_self_invalidation,
                   false
                 ),
               do: observation.lock

          {%{
             nodes: nodes,
             materialized: material,
             aliases: observation.aliases,
             lock_identity: lock_identity
           }, graph, known? and material_known?(material), materialized?}
        else
          material = materialized_inputs(observation, task, store)

          {%{
             aliases: observation.aliases,
             declarations: observation.declarations,
             lock: observation.lock,
             materialized: material
           }, %{}, material_known?(material),
           materialized?(observation.declarations, observation)}
        end

      :unknown ->
        {:unknown, %{}, false, false}
    end
  end

  defp closure(_, [], nodes, graph, known?, materialized?, _, _, _, _),
    do: {nodes, graph, known?, materialized?}

  defp closure(
         workspace,
         [{path, command, discovery, initial_state, selected?} | rest],
         nodes,
         graph,
         known?,
         materialized?,
         resolution,
         task,
         store,
         project_paths
       ) do
    path = Path.expand(path)
    physical = MixWorkspace.canonical_path(path)

    if physical == MixWorkspace.canonical_path(store.root) or
         String.starts_with?(physical, MixWorkspace.canonical_path(store.root) <> "/"),
       do: raise(ArgumentError, "state directory contains a dependency project")

    key = {physical, List.keyfind(command.env, "MIX_ENV", 0)}

    if Map.has_key?(nodes, key) do
      closure(
        workspace,
        rest,
        nodes,
        graph,
        known?,
        materialized?,
        resolution,
        task,
        store,
        project_paths
      )
    else
      case discovery || DependencyState.observe(path, command) do
        {:ok, observed} ->
          children = for dep <- observed.declarations, dep.path, do: dep
          # A path dependency is resolved by the consuming project's lock
          # and deps directory, not an unrelated checkout's own lockfile.
          complete? = materialized?(observed.declarations, resolution)
          state = initial_state || FileFingerprint.project(path, ".", store.root)
          node = dependency_node(state, observed, task, selected?)
          project = Path.relative_to(path, workspace.root)
          edges = Enum.map(children, &Path.relative_to(&1.path, workspace.root))
          graph = Map.update(graph, project, edges, &Enum.uniq(&1 ++ edges))

          next =
            Enum.map(children, fn dep ->
              env =
                Command.normalize_env([
                  {"MIX_ENV", dep.env} | List.keydelete(command.env, "MIX_ENV", 0)
                ])

              {dep.path, %{command | cd: dep.path, env: env}, nil, nil,
               Path.relative_to(dep.path, workspace.root) in project_paths}
            end)

          closure(
            workspace,
            next ++ rest,
            Map.put(nodes, key, node),
            graph,
            known? and state.known?,
            materialized? and complete?,
            resolution,
            task,
            store,
            project_paths
          )

        :unknown ->
          closure(
            workspace,
            rest,
            Map.put(nodes, key, :unknown),
            graph,
            false,
            false,
            resolution,
            task,
            store,
            project_paths
          )
      end
    end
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

  defp materialized?(deps, resolution) do
    paths_present? = Enum.all?(deps, &(is_nil(&1.path) or File.dir?(&1.path)))
    names = for dep <- deps, is_nil(dep.path), do: dep.app
    required = DependencyState.required_packages(names, resolution.lock)

    paths_present? and
      Enum.all?(required, fn name ->
        Map.has_key?(resolution.lock, name) and File.dir?(Path.join(resolution.deps_path, name))
      end)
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

  defp additional_inputs(workspace, command, config, store) do
    paths =
      Enum.map(workspace.inputs, &Path.expand(&1, workspace.root)) ++
        Enum.map(config.inputs, &Path.expand(&1, command.cd))

    Enum.map(Enum.uniq(paths), fn path -> {path, FileFingerprint.path_state(path, store.root)} end)
  end

  defp known_inputs?(inputs) do
    Enum.all?(inputs, fn {_, value} -> FileFingerprint.known?(value) and value != :missing end)
  end

  defp aggregate_docs(workspace, command, :docs, store, opts) do
    if command.id in Keyword.get(opts[:impact_policy] || [], :aggregate_docs_projects, []) do
      Enum.map(MixWorkspace.project_paths(workspace), fn path ->
        state = FileFingerprint.project(workspace.root, path, store.root)
        {path, if(state.known?, do: state.docs_hash, else: {:unknown, :docs_inputs})}
      end)
    else
      []
    end
  end

  defp aggregate_docs(_, _, _, _, _), do: []

  defp toolchain(command, env) do
    names =
      if Path.basename(command.command) == "mix",
        do: [command.command, "elixir", "erl"],
        else: [command.command]

    paths = Enum.map(names, &ProcessExecution.resolve_executable(&1, command))

    if Enum.any?(paths, &is_nil/1) do
      :unknown
    else
      files = Enum.map(paths, &{&1, FileFingerprint.path_state(&1)})

      selection =
        tool_versions(
          command.cd,
          Map.get(env, "ASDF_DEFAULT_TOOL_VERSIONS_FILENAME", ".tool-versions")
        )

      selection =
        case env["HOME"] do
          nil -> selection
          home -> [Path.join(home, ".tool-versions"), Path.join(home, ".asdfrc") | selection]
        end

      selection =
        if env["ASDF_CONFIG_FILE"], do: [env["ASDF_CONFIG_FILE"] | selection], else: selection

      configs = Enum.map(Enum.uniq(selection), &{&1, FileFingerprint.path_state(&1)})

      if known_inputs?(files) and
           Enum.all?(configs, fn {_, value} -> FileFingerprint.known?(value) end),
         do: {System.version(), System.otp_release(), files, configs},
         else: :unknown
    end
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

  defp reusable?(_command, %{read_only?: false}, _task, _), do: false
  defp reusable?(_command, _config, _task, :unknown), do: false

  defp reusable?(command, config, _task, dependency) do
    case {Path.basename(command.command), command.args} do
      {"mix", [task | args]} ->
        declared? = config.read_only? == true or not is_nil(config.evidence)

        known_task? =
          task in ["deps.get", "compile", "test", "format", "credo", "dialyzer", "docs"]

        (declared? or (known_task? and task not in dependency.aliases)) and
          (task != "format" or check_formatted?(args))

      _ ->
        true
    end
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
