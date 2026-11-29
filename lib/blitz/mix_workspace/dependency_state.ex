defmodule Blitz.MixWorkspace.DependencyState do
  @moduledoc false

  alias Blitz.{Command, MixWorkspace, Resources}
  alias Blitz.MixWorkspace.MixInspector
  alias Blitz.TestState.{FileFingerprint, Hash}

  @spec snapshot_all(map(), map(), keyword()) :: map()
  def snapshot_all(workspace, commands, opts \\ []) do
    with_observation_cache(opts, &snapshot_all_with_cache(workspace, commands, &1))
  end

  defp snapshot_all_with_cache(workspace, commands, opts) do
    active = active_roots!(workspace)

    selected_roots =
      Enum.flat_map(commands, fn {_id, command} ->
        case FileFingerprint.canonical_root(command.cd || Path.expand(command.id, workspace.root)) do
          {:ok, root} -> [root]
          {:unknown, _reason} -> []
        end
      end)

    opts = with_active_roots(opts, active)
    seeds = initial_snapshots(Map.take(active, selected_roots), active, opts)

    context = %{
      nodes: %{},
      active: active,
      workspace: workspace,
      opts: opts,
      seeds: seeds,
      extra: nil
    }

    {keys, context} =
      Enum.reduce(commands, {%{}, context}, fn {id, command}, {keys, context} ->
        {key, context} = enumerate(command, id, context)
        {Map.put(keys, id, key), context}
      end)

    Map.new(keys, fn {id, key} -> {id, state(key, id, context)} end)
  end

  @spec snapshot(map(), Command.t(), keyword()) :: map()
  def snapshot(workspace, command, opts \\ []) do
    with_observation_cache(opts, &snapshot_with_cache(workspace, command, &1))
  end

  defp snapshot_with_cache(workspace, command, opts) do
    context = observation_context(workspace, opts)
    {key, context} = enumerate(command, command.id, context)
    state(key, command.id, context)
  end

  # The isolated inspector already resolves the applicable dependency graph.
  # A conditional prerequisite needs that graph and its current guard, not
  # independent validation identities for each path dependency.
  @doc false
  @spec materialization_snapshot(map(), Command.t(), keyword()) :: map()
  def materialization_snapshot(workspace, command, opts \\ []) do
    with_observation_cache(opts, &materialization_with_cache(workspace, command, &1))
  end

  defp materialization_with_cache(workspace, command, opts) do
    context = observation_context(workspace, Keyword.put(opts, :materialization_only?, true))
    inspection_command = inspection_command(command, opts)
    path = command.cd || Path.expand(command.id, workspace.root)

    node =
      case FileFingerprint.canonical_root(path) do
        {:ok, root} ->
          key = {root, context_hash(inspection_command, opts)}
          {node, _context} = observe_locked_node(key, command.id, inspection_command, context)
          node

        {:unknown, reason} ->
          unknown_node(Path.expand(path), command.id, reason)
      end

    materialization_state(node)
  end

  defp materialization_state(node) do
    inspection = node.inspection
    {roots, scope_known?} = materialization_roots(node)

    %{
      root: node.root,
      status: if(node.reasons == [] and scope_known?, do: :ok, else: :unknown),
      reason: List.first(node.reasons),
      dependency_roots: Enum.uniq(roots),
      inspection: inspection,
      aliases: if(inspection, do: inspection["aliases"], else: []),
      acquisition_scope: scope(node)
    }
  end

  defp materialization_roots(%{
         inspection:
           %{"materialization" => %{"status" => "ok", "required" => required}} = inspection,
         command: command
       }) do
    direct_paths =
      Enum.filter(inspection["declarations"], fn declaration ->
        declaration["kind"] == "path" and
          applicable_declaration?(declaration, inspection, command)
      end)

    paths = required ++ direct_paths ++ inspection["materialization"]["path_dependencies"]

    paths
    |> Enum.map(& &1["path"])
    |> Enum.uniq()
    |> Enum.reduce({[], true}, fn path, {roots, known?} ->
      case FileFingerprint.canonical_root(path) do
        {:ok, root} -> {[root, path | roots], known?}
        {:unknown, _reason} -> {roots, false}
      end
    end)
  end

  defp materialization_roots(_node), do: {[], false}

  defp observation_context(workspace, opts) do
    active = active_roots!(workspace)

    %{
      nodes: %{},
      active: active,
      workspace: workspace,
      opts: with_active_roots(opts, active),
      seeds: %{},
      extra: nil
    }
  end

  # Project-scoped declarations use workspace IDs, not path guesses. Resolve
  # them against the same canonical root map used for dependency ownership.
  # A missing or undeclared root retains the conservative default guard.
  defp with_active_roots(opts, active) do
    opts = Keyword.put(opts, :active_roots, Map.keys(active))

    case opts[:inspection_inputs] do
      projects when is_map(projects) ->
        declarations =
          for {root, id} <- active,
              Map.has_key?(projects, id),
              into: %{},
              do: {root, projects[id]}

        Keyword.put(opts, :inspection_inputs, declarations)

      _other ->
        opts
    end
  end

  @doc false
  def acquisition_observation(command, opts) do
    with {:ok, root} <- FileFingerprint.canonical_root(command.cd || File.cwd!()),
         {:ok, inspection} <- MixInspector.inspect(command, opts) do
      %{
        inspection: inspection,
        aliases: inspection["aliases"],
        acquisition_scope: scope(%{root: root, command: command, inspection: inspection})
      }
    else
      _unknown -> %{inspection: nil, aliases: [], acquisition_scope: nil}
    end
  end

  @spec materialization(map(), Command.t() | nil) ::
          {:ok, :present} | {:missing, [term()]} | {:unknown, term()}
  def materialization(state, command \\ nil) do
    with :ok <- same_materialization_context(state, command),
         %{"materialization" => materialization} <- Map.get(state, :inspection),
         %{"status" => "ok", "required" => required} <- materialization do
      check_materialized(required)
    else
      {:unknown, _reason} = unknown -> unknown
      %{"status" => "unknown", "reason" => reason} -> {:unknown, {:materialization, reason}}
      _other -> {:unknown, :unknown_materialization_scope}
    end
  end

  defp check_materialized(required) do
    Enum.reduce_while(required, {:ok, []}, fn entry, {:ok, missing} ->
      case check_required(entry) do
        :ok -> {:cont, {:ok, missing}}
        {:missing, reason} -> {:cont, {:ok, [reason | missing]}}
        {:unknown, _reason} = unknown -> {:halt, unknown}
      end
    end)
    |> case do
      {:ok, []} -> {:ok, :present}
      {:ok, missing} -> {:missing, Enum.reverse(missing)}
      unknown -> unknown
    end
  end

  @spec acquisition_scope(map(), Command.t() | nil) :: {:ok, map()} | {:unknown, term()}
  def acquisition_scope(state, command \\ nil) do
    with :ok <- same_materialization_context(state, command),
         scope when is_map(scope) <- Map.get(state, :acquisition_scope) do
      {:ok, scope}
    else
      {:unknown, _reason} = unknown -> unknown
      _other -> {:unknown, :unknown_acquisition_scope}
    end
  end

  @spec compatible_acquisition?(map(), Command.t()) ::
          :ok | {:error, String.t()} | {:unknown, term()}
  def compatible_acquisition?(state, command) do
    with scope when is_map(scope) <- Map.get(state, :acquisition_scope),
         {:ok, restriction} <- MixInspector.acquisition_restriction(command.args),
         true <- restriction.acquisition? do
      check_acquisition_command(scope, command, restriction)
    else
      false -> {:unknown, :nonstandard_acquisition_command}
      {:unknown, _reason} = unknown -> unknown
      _other -> {:unknown, :unknown_acquisition_scope}
    end
  end

  defp check_acquisition_command(scope, command, restriction) do
    env = Map.new(command.env)
    requested_env = env["MIX_ENV"]
    requested_target = env["MIX_TARGET"]
    deps_path = env["MIX_DEPS_PATH"]
    root = Path.expand(command.cd || File.cwd!())

    cond do
      FileFingerprint.canonical_root(root) != {:ok, scope.root} ->
        {:error, "dependency preflight cwd differs from the dependent project"}

      conflicting_value?(requested_env, scope.env) ->
        {:error, "dependency preflight MIX_ENV conflicts with the dependent command"}

      conflicting_value?(requested_target, scope.target) ->
        {:error, "dependency preflight MIX_TARGET conflicts with the dependent command"}

      conflicting_path?(deps_path, root, scope.deps_path) ->
        {:error, "dependency preflight MIX_DEPS_PATH conflicts with the dependent command"}

      conflicting_value?(restriction.only, scope.env) ->
        {:error,
         "dependency preflight --only #{restriction.only} cannot cover the dependent #{scope.env} environment"}

      true ->
        :ok
    end
  end

  defp conflicting_value?(nil, _expected), do: false
  defp conflicting_value?(value, expected), do: value != expected
  defp conflicting_path?(nil, _root, _expected), do: false
  defp conflicting_path?(path, root, expected), do: Path.expand(path, root) != expected

  @spec compatible_scopes?(map(), map()) :: :ok | {:error, String.t()} | {:unknown, term()}
  def compatible_scopes?(%{acquisition_scope: downstream}, %{acquisition_scope: acquisition})
      when is_map(downstream) and is_map(acquisition) do
    fields = [:root, :env, :target, :deps_path, :lockfile, :declarations_hash]
    difference = Enum.find(fields, &(Map.get(downstream, &1) != Map.get(acquisition, &1)))

    cond do
      difference ->
        {:error,
         "dependency preflight #{difference} differs from the downstream acquisition scope"}

      not Map.get(acquisition, :acquisition?, false) ->
        {:unknown, :nonstandard_acquisition_scope}

      acquisition.only && acquisition.only != downstream.env ->
        {:error,
         "dependency preflight --only #{acquisition.only} cannot materialize downstream #{downstream.env} dependencies"}

      true ->
        :ok
    end
  end

  def compatible_scopes?(_downstream, _acquisition), do: {:unknown, :unknown_acquisition_scope}

  @spec known_prerequisite_missing?(map()) :: boolean()
  def known_prerequisite_missing?(state) do
    case Map.get(state, :inspection) do
      %{"declarations" => declarations, "lock" => lock, "paths" => paths} ->
        context = state.inspection["context"]
        scope = Map.get(state, :acquisition_scope, %{}) || %{}

        resolution_env =
          if Map.get(scope, :acquisition?, false), do: Map.get(scope, :only), else: context["env"]

        target = context["target"]

        applicable =
          Enum.filter(declarations, fn declaration ->
            declaration["kind"] in ["git", "hex"] and
              applicable?(declaration, resolution_env, target)
          end)

        missing_remote_inputs?(applicable, lock, paths["deps"])

      _other ->
        false
    end
  end

  defp missing_remote_inputs?([], _lock, _deps), do: false

  defp missing_remote_inputs?(applicable, lock, deps) do
    apps = Enum.map(applicable, & &1["app"])
    unambiguous? = length(apps) == length(Enum.uniq(apps))

    missing_checkout? =
      Enum.any?(apps, &match?({:error, :enoent}, File.stat(Path.join(deps, &1))))

    unambiguous? and (lock["status"] == "missing" or missing_checkout?)
  end

  defp enumerate(command, public_id, context) do
    inspection_command = inspection_command(command, context.opts)

    root_result =
      FileFingerprint.canonical_root(command.cd || Path.expand(public_id, context.workspace.root))

    root =
      case root_result do
        {:ok, root} -> root
        _other -> Path.expand(command.cd || public_id, context.workspace.root)
      end

    key = {root, context_hash(inspection_command, context.opts)}

    cond do
      Map.has_key?(context.nodes, key) ->
        {key, context}

      match?({:unknown, _}, root_result) ->
        {:unknown, reason} = root_result

        {key,
         %{context | nodes: Map.put(context.nodes, key, unknown_node(root, public_id, reason))}}

      true ->
        inspect_node(key, public_id, inspection_command, context)
    end
  end

  defp inspect_node(key, public_id, inspection_command, context) do
    {node, context} = observe_locked_node(key, public_id, inspection_command, context)
    {edges, reasons} = enumerate_edges(node, inspection_command, context)

    node = %{
      node
      | edges: edges,
        reasons: node.reasons ++ reasons,
        stability_reasons: node.stability_reasons ++ reasons
    }

    {key, %{context | nodes: Map.put(context.nodes, key, Map.delete(node, :dependency_views))}}
  end

  defp observe_locked_node({root, _context_hash} = key, public_id, command, context) do
    observe = fn -> observe_node(root, public_id, command, context) end

    # One inspection per identical invocation-local context; independent roots
    # and contexts never hold this lock while hashing dependency inputs.
    case context.opts[:memo] do
      nil ->
        observe.()

      memo ->
        case :global.trans({{__MODULE__, memo, key}, self()}, observe, [node()]) do
          :aborted -> observe.()
          result -> result
        end
    end
  end

  defp observe_node(root, public_id, command, context) do
    candidate = MixInspector.known_observation(%{command | cd: root}, context.opts)

    {basic, file_opts, extra, observation, context} =
      prepare_observation(root, command, context, candidate)

    node = build_node(root, public_id, {basic, file_opts}, extra, observation, command, context)
    {node, context}
  end

  # A declared configuration guard has its own explicit input observation.
  # A materialization hit needs no validation inventory. On a miss take the
  # complete pre-inspection snapshot before any project code executes.
  defp prepare_observation(root, command, context, candidate) do
    if projected_materialization?(root, context.opts, candidate) do
      projected = %{context | opts: Keyword.put(context.opts, :projected_materialization?, true)}

      case observe_inputs(root, command, projected, candidate) do
        {_, _, _, {:ok, _, {:cached, _, _}}, _} = result -> result
        _miss -> observe_inputs(root, command, context, candidate)
      end
    else
      observe_inputs(root, command, context, candidate)
    end
  end

  defp projected_materialization?(root, opts, {:ok, _record}) do
    opts[:materialization_only?] == true and
      is_list(MixInspector.inspection_inputs_for(root, opts)) and is_nil(opts[:inspector])
  end

  defp projected_materialization?(_root, _opts, _candidate), do: false

  defp observe_inputs(root, command, context, candidate) do
    {basic, file_opts} = prepare_basic(root, command, context, candidate)
    {extra, context} = workspace_inputs(context)

    inspect_opts =
      Keyword.merge(context.opts,
        input_hash: inspection_input_hash(basic, extra),
        defer_cache: true,
        inspection_candidate: candidate,
        cached_only?: context.opts[:projected_materialization?] == true
      )

    observation =
      if inspection_capacity?(context.opts) do
        inspect_project(%{command | cd: root}, inspect_opts)
      else
        {:unknown, :inspection_capacity_unavailable}
      end

    {extra, context} = verify_workspace_inputs(extra, context, observation)
    {basic, file_opts, extra, observation, context}
  end

  # Project code may read or change declared workspace inputs outside the
  # consumer's own inventory. Observe those inputs again after evaluation;
  # the inspector has already discarded the previous raw observation cache.
  defp verify_workspace_inputs(extra, context, {:ok, _inspection, :fresh}) do
    {current, context} = workspace_inputs(%{context | extra: nil})

    if extra.hash == current.hash and extra.reasons == current.reasons do
      {current, context}
    else
      {%{current | reasons: [:inspection_mutated_inputs | current.reasons]}, context}
    end
  end

  defp verify_workspace_inputs(extra, context, {:unknown, _reason}),
    do: {extra, %{context | extra: nil}}

  defp verify_workspace_inputs(extra, context, _cached), do: {extra, context}

  defp inspect_project(command, opts) do
    case Keyword.fetch(opts, :inspector) do
      :error ->
        MixInspector.observe(command, opts)

      {:ok, inspector} ->
        try do
          case inspector.(command, opts) do
            {:ok, observation} -> {:ok, observation, :fresh}
            {:unknown, _reason} = unknown -> unknown
          end
        after
          FileFingerprint.reset_observation(opts)
        end
    end
  end

  defp inspection_input_hash(
         %{status: :ok, declared_configuration: %{hash: inputs_hash}},
         %{hash: hash}
       )
       when is_binary(inputs_hash) and is_binary(hash),
       do: Hash.hash("inspection-declared-inputs", {inputs_hash, hash})

  defp inspection_input_hash(%{status: :ok, files_hash: files_hash}, %{hash: hash})
       when is_binary(files_hash) and is_binary(hash),
       do: Hash.hash("inspection-inputs", {files_hash, hash})

  defp inspection_input_hash(_basic, _extra), do: nil

  # The child returns the converged path closure in the consumer's context.
  # A dependency node is a current file observation plus that metadata, not a
  # second independent Mix project/graph evaluation. Every selected path is
  # represented once in the consumer's flat resolved closure, including
  # transitive paths.
  defp enumerate_edges(%{inspection: nil}, _command, _context), do: {[], []}

  defp enumerate_edges(node, command, context) do
    case node.inspection["materialization"] do
      %{"status" => "ok", "path_projects" => %{"status" => "ok", "projects" => projects}} = graph ->
        declarations = Map.new(graph["path_dependencies"], &{&1["app"], &1})
        path_opts = MixInspector.path_project_opts(node.inspection, context.opts)

        edges =
          Enum.map(projects, fn project ->
            declaration = Map.fetch!(declarations, project["app"])
            observe_dependency(node, command, context, project, declaration, path_opts)
          end)

        {edges, []}

      %{"status" => "ok", "path_projects" => %{"status" => "unknown", "reason" => reason}} ->
        {[], [{:path_project_inspection, reason}]}

      _unknown ->
        # An unresolved path graph cannot establish declaration stability for
        # acquisition either. Remote-only acquisition retains its separate
        # post-lock contract when no path closure is known.
        if applicable_path_dependency?(node, command),
          do: {[], [:unknown_path_dependency_graph]},
          else: {[], []}
    end
  end

  defp applicable_path_dependency?(node, command) do
    Enum.any?(node.inspection["declarations"], fn declaration ->
      declaration["kind"] == "path" and
        applicable_declaration?(declaration, node.inspection, command)
    end)
  end

  defp observe_dependency(node, command, context, project, declaration, path_opts) do
    path = declaration["path"]
    root = project["paths"]["root"]
    id = active_id(root, context.active)

    child =
      cond do
        FileFingerprint.canonical_root(path) != {:ok, root} ->
          unknown_node(root, id, :changed_path_dependency_root)

        root == node.root ->
          unknown_node(root, id, {:dependency_cycle, root})

        true ->
          dependency_node(node, command, project, declaration, path_opts, id)
      end

    %{identity: declaration, node: child, root: root, direct?: project["direct"]}
  end

  defp dependency_node(node, command, project, declaration, path_opts, id) do
    root = project["paths"]["root"]
    basic = dependency_basic(node, project, path_opts)

    expected = [
      {project["paths"]["mix"], project["mix_digest"]},
      {project["paths"]["lock"], project["lock"]["digest"]}
    ]

    reasons =
      if FileFingerprint.matches_contents?(basic.entries, root, expected),
        do: basic.unknown_reasons,
        else: [:inspection_mutated_inputs | basic.unknown_reasons]

    env =
      Enum.reduce(declaration["system_env"], Map.new(command.env), fn [name, value], env ->
        Map.put(env, name, value)
      end)

    # Mix.env is carried separately in the evaluated project context. The OS
    # MIX_ENV remains the consumer's explicit environment unless system_env
    # overrides it, just as during the actual Mix dependency load.
    inspection =
      project
      |> Map.put("toolchain", node.inspection["toolchain"])
      |> Map.put("toolchain_identity", node.inspection["toolchain_identity"])

    %{
      root: root,
      id: id,
      basic: basic,
      inspection: inspection,
      extra_hash: node.extra_hash,
      command: %{command | cd: root, env: Enum.sort(env)},
      edges: [],
      reasons: reasons,
      stability_reasons: reasons,
      context_hash: Hash.hash("resolved-path-context", {declaration, project["context"]})
    }
  end

  defp dependency_basic(node, project, path_opts) do
    paths = project["paths"]
    root = paths["root"]

    case node.dependency_views[project["app"]] do
      %{root: ^root} = view ->
        FileFingerprint.project_from_observation(view, ".")

      _other ->
        opts = path_opts ++ FileFingerprint.configured_opts(root, paths)
        FileFingerprint.project(root, ".", opts)
    end
  end

  defp build_node(root, id, basic, extra, {:ok, inspection, origin}, command, context) do
    opts = inspection_file_opts(context, root, command, inspection)

    {refined, file_reasons, views} =
      refine_observation(basic, opts, extra, inspection, origin, command, context.opts)

    missing_locks = missing_dependency_locks(inspection, command)

    %{
      root: root,
      id: id,
      basic: refined,
      inspection: inspection,
      extra_hash: extra.hash,
      command: command,
      edges: [],
      reasons: file_reasons ++ missing_locks ++ materialization_reasons(inspection),
      stability_reasons: file_reasons,
      dependency_views: views,
      context_hash: context_hash(command, context.opts)
    }
  end

  defp build_node(root, id, {basic, _file_opts}, extra, {:unknown, reason}, command, context) do
    %{
      root: root,
      id: id,
      basic: basic,
      inspection: nil,
      extra_hash: extra.hash,
      command: command,
      edges: [],
      reasons: [reason | basic.unknown_reasons ++ extra.reasons],
      stability_reasons: [reason | basic.unknown_reasons ++ extra.reasons],
      context_hash: context_hash(command, context.opts)
    }
  end

  defp missing_dependency_locks(inspection, command) do
    direct =
      for dep <- inspection["declarations"],
          dep["kind"] != "path" and is_nil(dep["lock"]) and
            applicable_declaration?(dep, inspection, command),
          do: {:unresolved_dependency, dep["app"]}

    resolved =
      for %{"kind" => "remote", "locked" => false, "app" => app} <-
            Map.get(inspection["materialization"], "required", []),
          do: {:unresolved_dependency, app}

    Enum.uniq(direct ++ resolved)
  end

  # On a guarded cache hit, the first snapshot already used the resolved
  # input surface if these options are equal. No project code has run between
  # that snapshot and the dependency guard. Reuse the completed observation,
  # not a fingerprint from another task or execution boundary.
  defp refine_observation(
         {basic, basic_opts},
         opts,
         extra,
         _inspection,
         {:cached, _record, views},
         _command,
         _opts
       )
       when basic_opts == opts,
       do: {basic, basic.unknown_reasons ++ extra.reasons, views}

  defp refine_observation(
         {basic, before_opts},
         opts,
         extra,
         inspection,
         origin,
         command,
         context_opts
       ) do
    refined = basic |> FileFingerprint.refine(opts) |> declared_configuration(opts, context_opts)
    file_reasons = refined.unknown_reasons ++ extra.reasons

    changed? =
      inspection_changed?(basic, refined) or
        declared_configuration_changed?(basic, refined, before_opts, opts, context_opts)

    file_reasons =
      if changed?, do: [:inspection_mutated_inputs | file_reasons], else: file_reasons

    {file_reasons, views} =
      if file_reasons == [] do
        full_input_hash = inspection_input_hash(refined, extra)

        case MixInspector.cache_observation(
               %{command | cd: basic.root},
               inspection,
               full_input_hash,
               context_opts,
               origin
             ) do
          {:ok, views} -> {[], views}
          :changed -> {[:inspection_mutated_inputs], %{}}
        end
      else
        {file_reasons, %{}}
      end

    {refined, file_reasons, views}
  end

  # Recheck the same pre-evaluation declaration, even when Mix has returned
  # different configured paths. This also detects edits to ignored explicit
  # inputs that the ordinary validation inventory could not have discovered.
  defp declared_configuration_changed?(
         %{declared_configuration: before, root: root},
         refined,
         before_opts,
         opts,
         context_opts
       ) do
    current =
      if before_opts == opts do
        refined.declared_configuration
      else
        declared = MixInspector.inspection_inputs_for(root, context_opts)
        FileFingerprint.configuration_inputs(root, declared, before_opts)
      end

    before.hash != current.hash or before.reasons != current.reasons
  end

  defp declared_configuration_changed?(_basic, _refined, _before_opts, _opts, _context_opts),
    do: false

  defp state(key, public_id, context) do
    node = Map.fetch!(context.nodes, key)
    conflict? = conflicting_contexts?(node)
    source = closure(node, :source, conflict?)
    declaration = closure(node, :declaration, conflict?)
    stability = closure(node, :stability, conflict?)
    roots = [node.root | Enum.map(node.edges, & &1.root)] |> Enum.uniq() |> Enum.sort()

    dependencies = local_ids(roots, context.active) -- [public_id]
    direct_roots = for %{direct?: true, root: root} <- node.edges, do: root
    direct_dependencies = local_ids(direct_roots, context.active)

    reasons = closure_reasons(source) ++ closure_reasons(declaration)
    inspection = node.inspection
    scope = scope(node)

    state =
      node.basic
      |> Map.delete(:declared_configuration)
      |> Map.merge(%{
        project_path: public_id,
        status: if(reasons == [], do: :ok, else: :unknown),
        reason: List.first(reasons),
        unknown_reasons: Enum.uniq(reasons),
        inspection: inspection,
        aliases: if(inspection, do: inspection["aliases"], else: []),
        opaque_tasks: if(inspection, do: inspection["opaque_tasks"], else: []),
        toolchain:
          if(inspection,
            do: Map.put(inspection["toolchain"], "identity", inspection["toolchain_identity"]),
            else: nil
          ),
        effective_context: if(inspection, do: inspection["context"], else: nil),
        dependency_hash: known_value(source),
        dependency_declaration_hash: known_value(declaration),
        declaration_stability_hash: known_value(stability),
        workspace_invalidators_hash: node.extra_hash,
        dependencies: if(inspection, do: inspection["declarations"], else: []),
        local_dependencies: direct_dependencies,
        transitive_local_dependencies: dependencies,
        dependency_roots: roots,
        acquisition_scope: scope
      })

    materialization = materialization(state)
    state = Map.put(state, :materialization, materialization)

    semantic =
      Map.take(state, [
        :root,
        :project_path,
        :files_hash,
        :dependency_hash,
        :workspace_invalidators_hash,
        :toolchain,
        :effective_context
      ])

    Map.put(
      state,
      :project_state_hash,
      if(state.status == :ok, do: Hash.hash("project-state", semantic), else: nil)
    )
  end

  defp local_ids(roots, active) do
    roots
    |> Enum.map(&active[&1])
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # Mix already supplies the complete selected path closure. Its path nodes
  # are leaves in the consumer's identity, not independently resolved graphs.
  # Keep the existing domain, own identity and sorted child digests unchanged.
  defp closure(node, mode, conflict?) do
    reasons = reasons_for(node, mode)

    {children, reasons} =
      Enum.reduce(node.edges, {[], reasons}, fn edge, acc ->
        append_dependency_digest(edge, mode, acc)
      end)

    reasons = if conflict?, do: [:conflicting_dependency_contexts | reasons], else: reasons
    closure_digest(node, mode, children, reasons)
  end

  defp append_dependency_digest(edge, mode, {children, reasons}) do
    case closure_digest(edge.node, mode, [], reasons_for(edge.node, mode)) do
      {:ok, digest} -> {[{edge_identity(edge.identity, mode), digest} | children], reasons}
      {:unknown, errors} -> {children, List.wrap(errors) ++ reasons}
    end
  end

  defp closure_digest(node, mode, children, []) do
    Hash.safe_hash("resolved-dependency-closure:" <> Atom.to_string(mode), %{
      own: own_identity(node, mode),
      children: Enum.sort(children)
    })
  end

  defp closure_digest(_node, _mode, _children, reasons), do: {:unknown, Enum.uniq(reasons)}

  defp reasons_for(node, :stability), do: node.stability_reasons
  defp reasons_for(node, _mode), do: node.reasons

  defp own_identity(node, mode) do
    basic = node.basic
    inspection = node.inspection

    common = %{
      root: node.root,
      context: inspection["context"],
      effective_env: Map.new(node.command.env),
      toolchain: {inspection["toolchain"], inspection["toolchain_identity"]},
      semantic_config: inspection["semantic_config"]["common"],
      mix: basic.mix_exs_hash,
      config: basic.config_hash,
      extra: node.extra_hash,
      declarations: Enum.map(inspection["declarations"], &edge_identity(&1, mode)),
      lock:
        if(mode == :stability,
          do: nil,
          else: {basic.mix_lock_hash, inspection["lock"], inspection["resolution_lock"]}
        )
    }

    common =
      if mode != :stability and is_map(inspection["materialization"]) do
        Map.put(common, :resolved, inspection["materialization"]["required"])
      else
        common
      end

    if mode == :source,
      do: Map.merge(common, %{source: basic.source_hash, other: basic.other_hash}),
      else: common
  end

  defp edge_identity(identity, :stability), do: Map.delete(identity, "lock")
  defp edge_identity(identity, _mode), do: identity

  defp conflicting_contexts?(node) do
    [node | Enum.map(node.edges, & &1.node)]
    |> Enum.group_by(& &1.root, & &1.context_hash)
    |> Enum.any?(fn {_root, contexts} -> length(Enum.uniq(contexts)) > 1 end)
  end

  defp active_roots!(workspace) do
    Enum.reduce(MixWorkspace.project_paths(workspace), %{}, fn id, roots ->
      register_active_root(id, roots, workspace.root)
    end)
  end

  defp register_active_root(id, roots, workspace_root) do
    case FileFingerprint.canonical_root(Path.expand(id, workspace_root)) do
      {:ok, root} ->
        if previous = Map.get(roots, root) do
          raise ArgumentError,
                "workspace projects #{inspect(previous)} and #{inspect(id)} alias the same directory"
        end

        Map.put(roots, root, id)

      {:unknown, _reason} ->
        roots
    end
  end

  defp initial_snapshots(selected, active, opts) do
    parallelism = planning_parallelism(opts)

    selected
    |> Task.async_stream(fn {root, _id} -> {root, initial_file_snapshot(root, active, opts)} end,
      max_concurrency: parallelism,
      ordered: true,
      timeout: :infinity
    )
    |> Enum.reduce(%{}, fn
      {:ok, {root, snapshot}}, acc -> Map.put(acc, root, snapshot)
      {:exit, _reason}, acc -> acc
    end)
  end

  defp initial_file_snapshot(root, active, opts) do
    snapshot = Keyword.get(opts, :file_snapshot, &FileFingerprint.project/3)
    snapshot.(root, ".", Keyword.put(opts, :declared_roots, Map.keys(active)))
  end

  defp inspection_capacity?(opts) do
    case Keyword.fetch(opts, :planning_capacity) do
      :error ->
        true

      {:ok, nil} ->
        false

      {:ok, capacity} ->
        memory = Resources.initial_available_mib(capacity)
        is_integer(memory) and memory >= 384 and capacity.cpu_millicpus > 0
    end
  end

  defp planning_parallelism(opts) do
    if Keyword.get(opts, :serial_planning?, false),
      do: 1,
      else: planning_slots(Keyword.get_lazy(opts, :planning_capacity, &Resources.detect/0))
  end

  defp planning_slots(nil), do: 1

  defp planning_slots(capacity) do
    cpu_slots = max(1, div(capacity.cpu_millicpus, 1000))
    memory = Resources.initial_available_mib(capacity)
    memory_slots = if is_integer(memory), do: max(1, div(memory, 128)), else: 1
    min(System.schedulers_online(), min(cpu_slots, memory_slots))
  end

  defp workspace_inputs(%{extra: extra} = context) when is_map(extra),
    do: {extra, context}

  defp workspace_inputs(context) do
    paths =
      [
        Path.join(context.workspace.root, "mix.exs")
        | Keyword.get(context.opts, :workspace_invalidators, [])
      ]
      |> Enum.uniq()

    root = Path.expand(context.workspace.root)
    extra = FileFingerprint.inputs(root, paths, context.opts)
    {extra, %{context | extra: extra}}
  end

  defp prepare_basic(root, command, context, candidate) do
    inspection =
      case candidate do
        {:ok, record} -> record["observation"]
        :miss -> nil
      end

    opts = inspection_file_opts(context, root, command, inspection)

    basic = basic_observation(root, opts, context)
    {declared_configuration(basic, opts, context.opts), opts}
  end

  defp basic_observation(root, opts, context) do
    if context.opts[:projected_materialization?] do
      %{
        root: root,
        project_path: ".",
        status: :ok,
        entries: %{},
        counters: %{},
        discovered_paths: MapSet.new(),
        unknown_reasons: [],
        reason: nil
      }
    else
      case Map.get(context.seeds, root) do
        nil -> FileFingerprint.project(root, ".", opts)
        seed -> FileFingerprint.refine(seed, opts)
      end
    end
  end

  defp declared_configuration(basic, file_opts, context_opts) do
    case MixInspector.inspection_inputs_for(basic.root, context_opts) do
      nil ->
        basic

      declared ->
        guard = FileFingerprint.configuration_inputs(basic.root, declared, file_opts)
        reasons = basic.unknown_reasons ++ guard.reasons

        basic
        |> Map.put(:declared_configuration, Map.take(guard, [:hash, :reasons]))
        |> Map.merge(%{
          unknown_reasons: reasons,
          reason: List.first(reasons),
          status: if(reasons == [], do: basic.status, else: :unknown)
        })
    end
  end

  defp inspection_file_opts(context, root, command, nil),
    do: node_file_opts(context, root, command, nil, [])

  defp inspection_file_opts(context, root, command, inspection) do
    path_roots =
      inspection["declarations"] |> Enum.filter(&(&1["kind"] == "path")) |> Enum.map(& &1["path"])

    node_file_opts(context, root, command, inspection["paths"], path_roots)
  end

  defp node_file_opts(context, root, command, paths, path_roots) do
    roots = Enum.sort(Enum.uniq(Map.keys(context.active) ++ path_roots))

    configured_file_opts(context, root, paths)
    |> with_argument_inputs(command)
    |> Keyword.put(:declared_roots, roots)
  end

  defp with_argument_inputs(opts, command) do
    inputs = MixInspector.argument_inputs(command)

    Keyword.update(
      opts,
      :config_paths,
      ["config/config.exs", ".formatter.exs", ".credo.exs"] ++ inputs,
      &(&1 ++ inputs)
    )
  end

  defp configured_file_opts(context, root, nil), do: file_opts(context, root)

  defp configured_file_opts(context, root, paths),
    do: file_opts(context, root) ++ FileFingerprint.configured_opts(root, paths)

  defp file_opts(context, root) do
    opts =
      Keyword.take(context.opts, [:store_dir, :counters, :git_options, :observation_cache]) ++
        [declared_roots: Map.keys(context.active)]

    declared = MixInspector.inspection_inputs_for(root, context.opts)

    if context.opts[:materialization_only?] == true and is_nil(declared),
      do: Keyword.put(opts, :inspection_projection, :all_files),
      else: opts
  end

  defp inspection_command(command, opts) do
    case Keyword.get(opts, :inspection_command) do
      nil -> command
      %Command{} = inspection -> %{inspection | cd: command.cd, env: command.env}
      map when is_map(map) -> Map.get(map, command.id, command)
    end
  end

  defp context_hash(command, opts),
    do:
      Hash.hash(
        "dependency-context",
        {command.command, command.args, Keyword.get(opts, :project_argv, command.args),
         Map.new(command.env), MixInspector.acquisition_restriction(command.args),
         Keyword.get(opts, :resolution_lockfile), Keyword.get(opts, :inspection_schedulers)}
      )

  defp within?(path, root), do: path == root or String.starts_with?(path, root <> "/")
  defp active_id(root, active), do: Map.get(active, Path.expand(root), Path.expand(root))
  defp closure_reasons({:ok, _digest}), do: []
  defp closure_reasons({:unknown, reasons}) when is_list(reasons), do: reasons
  defp closure_reasons({:unknown, reason}), do: [reason]
  defp known_value({:ok, value}), do: value
  defp known_value({:unknown, _reason}), do: nil

  defp scope(%{inspection: nil}), do: nil

  defp scope(node) do
    inspection = node.inspection
    {:ok, restriction} = MixInspector.acquisition_restriction(node.command.args)
    %{"deps" => deps_path, "lock" => lockfile} = inspection["paths"]

    %{
      root: node.root,
      env: inspection["context"]["env"],
      target: inspection["context"]["target"],
      deps_path: deps_path,
      lockfile: lockfile,
      owned_paths?: Enum.all?([lockfile, deps_path], &owned_acquisition_path?(&1, node.root)),
      only: restriction.only,
      acquisition?: restriction.acquisition?,
      declarations_hash: Hash.hash("acquisition-declarations", inspection["declarations"])
    }
  end

  # The graph can be incomplete when a checkout is missing. A standard fetch
  # still has a known write scope if its lock and checkout paths are owned.
  defp owned_acquisition_path?(path, root) do
    case File.lstat(path) do
      {:ok, _stat} ->
        case FileFingerprint.canonical_path(path) do
          {:ok, canonical} -> within?(canonical, root)
          {:unknown, _reason} -> false
        end

      {:error, :enoent} ->
        within?(path, root) and owned_acquisition_path?(Path.dirname(path), root)

      {:error, _reason} ->
        false
    end
  end

  defp materialization_reasons(%{
         "materialization" => %{"status" => "unknown", "reason" => reason}
       }),
       do: [{:dependency_resolution, reason}]

  defp materialization_reasons(_inspection), do: []

  defp applicable_declaration?(declaration, inspection, command) do
    {:ok, restriction} = MixInspector.acquisition_restriction(command.args)
    env = if restriction.acquisition?, do: restriction.only, else: inspection["context"]["env"]
    target = inspection["context"]["target"]

    applicable?(declaration, env, target)
  end

  defp applicable?(declaration, env, target) do
    (is_nil(env) or is_nil(declaration["only"]) or env in declaration["only"]) and
      (is_nil(declaration["targets"]) or target in declaration["targets"])
  end

  defp same_materialization_context(_state, nil), do: :ok

  defp same_materialization_context(%{acquisition_scope: scope}, command) when is_map(scope) do
    with {:ok, restriction} <- MixInspector.acquisition_restriction(command.args),
         :ok <- same_acquisition_restriction(scope, restriction) do
      same_acquisition_location(scope, command)
    end
  end

  defp same_materialization_context(_state, _command), do: {:unknown, :unknown_acquisition_scope}

  defp same_acquisition_restriction(scope, restriction) do
    cond do
      restriction.acquisition? != Map.get(scope, :acquisition?, false) ->
        {:unknown, :changed_acquisition_kind}

      restriction.acquisition? and restriction.only != scope.only ->
        {:unknown, :changed_acquisition_restriction}

      true ->
        :ok
    end
  end

  defp same_acquisition_location(scope, command) do
    env = Map.new(command.env)

    cond do
      FileFingerprint.canonical_root(command.cd || File.cwd!()) != {:ok, scope.root} ->
        {:unknown, :changed_acquisition_cwd}

      conflicting_value?(env["MIX_ENV"], scope.env) ->
        {:unknown, :changed_acquisition_environment}

      conflicting_value?(env["MIX_TARGET"], scope.target) ->
        {:unknown, :changed_acquisition_target}

      conflicting_path?(env["MIX_DEPS_PATH"], scope.root, scope.deps_path) ->
        {:unknown, :changed_acquisition_path}

      true ->
        :ok
    end
  end

  defp check_required(%{"kind" => "remote", "locked" => false, "app" => app}),
    do: {:missing, {:missing_lock, app}}

  defp check_required(%{"path" => path, "app" => app}) do
    case File.stat(path) do
      {:ok, %{type: :directory}} -> :ok
      {:error, :enoent} -> {:missing, {:missing_dependency, app, path}}
      {:ok, _stat} -> {:missing, {:dependency_not_directory, app, path}}
      {:error, reason} -> {:unknown, {:dependency_stat, app, reason}}
    end
  end

  defp inspection_changed?(before, after_snapshot) do
    Enum.any?(after_snapshot.entries, fn {path, entry} ->
      case Map.fetch(before.entries, path) do
        {:ok, previous} ->
          Map.drop(previous, [:identity, :target_identity]) !=
            Map.drop(entry, [:identity, :target_identity])

        :error ->
          MapSet.member?(after_snapshot.discovered_paths, path) and entry.status == :present
      end
    end) or FileFingerprint.lost_input?(before, after_snapshot)
  end

  defp with_observation_cache(opts, fun) do
    case Keyword.get(opts, :observation_cache) do
      nil ->
        table = :ets.new(:blitz_observation_cache, [:set, :public])

        try do
          fun.(Keyword.put(opts, :observation_cache, table))
        after
          :ets.delete(table)
        end

      _table ->
        fun.(opts)
    end
  end

  defp unknown_node(root, id, reason) do
    basic = %{
      root: root,
      project_path: id,
      status: :unknown,
      reason: reason,
      unknown_reasons: [reason],
      entries: %{},
      discovered_paths: MapSet.new(),
      counters: %{},
      files_hash: nil,
      source_hash: nil,
      test_hash: nil,
      docs_hash: nil,
      format_hash: nil,
      credo_hash: nil,
      config_hash: nil,
      other_hash: nil,
      extra_hash: nil,
      mix_exs_hash: nil,
      mix_lock_hash: nil
    }

    %{
      root: root,
      id: id,
      basic: basic,
      inspection: nil,
      extra_hash: nil,
      command: nil,
      edges: [],
      reasons: [reason],
      stability_reasons: [reason],
      context_hash: nil
    }
  end
end
