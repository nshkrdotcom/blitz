defmodule Blitz.MixWorkspace.Impact do
  @moduledoc """
  Automatic Mix workspace impact analysis and exact historical task evidence.
  Ready commands use the same resource scheduler as ordinary workspace work.
  """

  alias Blitz.{MixWorkspace, Result, Runner}
  alias Blitz.MixWorkspace.{DependencyState, ProjectState}
  alias Blitz.TestState.{FileFingerprint, Git, Hash, Store}

  @closure_tasks [:compile, :test, :dialyzer, :docs, :deps_get]
  @all_known_tasks [:deps_get, :format, :compile, :test, :credo, :dialyzer, :docs]

  @type task_spec :: atom() | {atom(), [String.t()]} | {atom(), [String.t()], keyword()}

  @doc "Runs one workspace task with automatic impact analysis and passing evidence."
  def run!(workspace, task, args \\ [], opts \\ []) when is_atom(task) do
    run_many!(workspace, [{task, args}], opts) |> hd()
  end

  @doc "Runs an ordered workspace pipeline with readiness-time evidence checks."
  def run_many!(workspace_config, specs, opts \\ []) do
    workspace = MixWorkspace.load!(workspace_config)
    store = Store.new(workspace.root, opts)
    git = Git.metadata(workspace.root)
    specs = Enum.map(specs, &normalize_task_spec/1)
    validate_store!(workspace, store)

    if opts[:dry_run] do
      deadline = planning_deadline(opts)

      workspace
      |> blueprints(specs, store, git, opts, deadline)
      |> Enum.map(fn plan ->
        plan = observe_plan(plan, deadline)
        print_dry_run!(plan)
        summary(plan)
      end)
    else
      Store.with_lock(store, fn fresh_index? ->
        run_locked!(workspace, specs, store, git, opts, fresh_index?)
      end)
    end
  end

  defp run_locked!(workspace, specs, store, git, opts, fresh_index?) do
    Store.compact_audit!(store)
    deadline = planning_deadline(opts)
    plans = blueprints(workspace, specs, store, git, opts, deadline)
    digest = pipeline_hash(plans, specs, opts, git)

    case fast_pipeline(plans, store, digest, opts, git, deadline) do
      {:ok, summaries} ->
        if prune_requested?(opts), do: Store.prune!(store)
        summaries

      :miss ->
        execute_plans!(plans, store, digest, opts, git, fresh_index?)
    end
  end

  @doc "Observes the current task plan without executing commands or publishing evidence."
  def plan(workspace_config, task, args \\ [], opts \\ []) do
    workspace = MixWorkspace.load!(workspace_config)
    store = Store.new(workspace.root, opts)
    validate_store!(workspace, store)
    deadline = planning_deadline(opts)

    [plan] =
      blueprints(
        workspace,
        [{task, args, []}],
        store,
        Git.metadata(workspace.root),
        opts,
        deadline
      )

    observe_plan(plan, deadline)
  end

  defp planning_deadline(opts),
    do: DependencyState.deadline(Keyword.get(opts[:runner] || [], :timeout, :infinity))

  defp blueprints(workspace, specs, store, git, opts, deadline) do
    paths = MixWorkspace.project_paths(workspace)

    Enum.map(specs, fn {task, args, task_opts} ->
      if Keyword.has_key?(task_opts, :runner),
        do:
          raise(ArgumentError, "runner options belong to the invocation, not an individual task")

      options = Keyword.merge(opts, task_opts)
      policy = Keyword.get(options, :impact_policy, [])
      {workspace_hash, _} = workspace_state(workspace, policy, paths)

      selected =
        if options[:only_projects],
          do: Enum.filter(paths, &(&1 in options[:only_projects])),
          else: paths

      stages =
        workspace
        |> MixWorkspace.plan_until(task, args, deadline, selected,
          runner: opts[:runner] || [],
          inspect?: true,
          command_mapper: options[:command_mapper]
        )
        |> Enum.map(fn stage ->
          Map.put(stage, :preflight?, stage.task == :deps_get and task != :deps_get)
        end)
        |> Enum.reject(&(&1.commands == []))

      targets = stages |> Enum.reject(& &1.preflight?) |> Enum.flat_map(& &1.commands)

      if options[:command_mapper],
        do: validate_store_roots!(store, Enum.map(targets, &(&1.cd || File.cwd!())))

      targets = Map.new(targets, &{&1.id, &1})

      %{
        workspace: workspace,
        task: task,
        stages: stages,
        store: store,
        git: git,
        opts: options,
        policy: policy,
        project_paths: paths,
        targets: targets,
        workspace_state_hash: workspace_hash
      }
    end)
  end

  defp normalize_task_spec(task) when is_atom(task), do: {task, [], []}

  defp normalize_task_spec({task, args}) when is_atom(task) and is_list(args),
    do: {task, args, []}

  defp normalize_task_spec({task, args, opts})
       when is_atom(task) and is_list(args) and is_list(opts) do
    {task, args, opts}
  end

  defp validate_store!(workspace, store) do
    roots = [
      workspace.root
      | Enum.map(MixWorkspace.project_paths(workspace), &Path.expand(&1, workspace.root))
    ]

    validate_store_roots!(store, roots)
  end

  defp validate_store_roots!(store, roots) do
    roots = Enum.map(roots, &MixWorkspace.canonical_path/1)
    physical = MixWorkspace.canonical_path(store.root)

    if Enum.any?(roots, &(&1 == physical or String.starts_with?(&1, physical <> "/"))),
      do: raise(ArgumentError, "state directory cannot contain the workspace or a project")
  end

  # Baselines and changed paths explain decisions, but never authorize a pass.
  # Load them only when producing diagnostics or entering normal scheduling.
  defp with_diagnostics(plan) do
    baseline =
      case Store.latest_clean_baseline(plan.store, plan.workspace_state_hash) do
        {:ok, entries} -> entries
        :error -> nil
      end

    Map.merge(plan, %{baseline: baseline, changed: changed_files(plan.workspace.root, plan.opts)})
  end

  defp observe_plan(plan, deadline) do
    plan = with_diagnostics(plan)

    stages =
      Enum.map(plan.stages, fn stage ->
        Map.put(
          stage,
          :decisions,
          Enum.map(stage.commands, &decision(plan, stage, &1, deadline, true))
        )
      end)

    graph =
      stages
      |> Enum.flat_map(& &1.decisions)
      |> Enum.reduce(%{}, fn d, graph ->
        Map.merge(graph, d.graph, fn _, a, b -> Enum.uniq(a ++ b) end)
      end)

    Map.merge(plan, %{stages: stages, graph: graph})
  end

  defp observe(plan, stage, command, deadline \\ nil, diagnostics? \\ false) do
    {workspace_hash, workspace_known?} =
      workspace_state(plan.workspace, plan.policy, plan.project_paths)

    input =
      ProjectState.snapshot(
        plan.workspace,
        command,
        stage.task,
        plan.store,
        plan.opts,
        plan.project_paths,
        deadline,
        diagnostics?
      )

    Map.merge(input, %{
      task_state_hash: Hash.hash("task state", {workspace_hash, input.hash}),
      workspace_state_hash: workspace_hash,
      known?: input.known? and workspace_known?
    })
  end

  defp decision(plan, stage, command, deadline \\ nil, diagnostics? \\ false) do
    deadline = deadline || planning_deadline(plan.opts)

    acquisition =
      if stage.preflight? do
        MixWorkspace.acquisition_status(
          Map.fetch!(plan.targets, command.id),
          deadline,
          plan.opts[:runner] || [],
          true
        )
      else
        :needed
      end

    if stage.preflight? and
         (acquisition == :unknown or (acquisition == :ready and plan.opts[:force] != true)) do
      # Unknown discovery cannot authorize an automatic mutation. Neither
      # this omission nor a materialized directory is passing evidence.
      %{
        command: command,
        task: stage.task,
        decision: :skip,
        reason:
          if(acquisition == :ready,
            do: "dependencies already materialized",
            else: "dependency state unknown; no proven acquisition needed"
          ),
        coverage_source: :preflight,
        task_state_hash: Hash.hash("preflight", {command.id, command.args, command.env}),
        workspace_state_hash: plan.workspace_state_hash,
        project_task_hash: nil,
        env_hash: nil,
        graph: %{},
        covered?: false,
        impacted?: false,
        baseline_available?: not is_nil(plan.baseline),
        baseline_covered?: false,
        known?: acquisition == :ready,
        materialized?: acquisition == :ready,
        outputs?: true,
        reusable?: false,
        semantics: {:acquisition, :deps_get},
        command_hash: command_family(command)
      }
    else
      input = observe(plan, stage, command, deadline, diagnostics?)
      decide(plan, stage, command, input)
    end
  end

  defp decide(plan, stage, command, input) do
    digest = input.task_state_hash
    baseline = if plan.workspace_state_hash == input.workspace_state_hash, do: plan.baseline
    covered? = input.known? and Store.covered?(plan.store, digest)

    baseline? =
      not is_nil(baseline) and
        Store.covered_by_baseline?(baseline, command.id, stage.task, digest)

    {changed?, change_reason} = project_impact(plan, stage.task, command, input.graph)
    coverage = {covered?, baseline?, changed?, change_reason}

    {decision, reason, source} =
      select_decision(plan.opts[:force], stage.preflight?, input, coverage)

    Map.merge(input, %{
      command: command,
      task: stage.task,
      decision: decision,
      reason: reason,
      coverage_source: source,
      covered?: covered?,
      impacted?: changed?,
      baseline_covered?: covered? and baseline?,
      baseline_available?: not is_nil(baseline),
      command_hash: command_family(command)
    })
  end

  # If inputs are unknown, invalidate the matching invocation family even
  # when equivalent child environments were expressed differently. Exact
  # verified records still distinguish every effective input.
  defp command_family(command) do
    cwd = MixWorkspace.canonical_path(Path.expand(command.cd || File.cwd!()))
    Hash.hash("command family", {command.command, command.args, cwd})
  end

  defp project_impact(plan, task, command, graph) do
    impacted = impacted_by_task(plan.project_paths, graph, plan.policy, plan.changed)
    path = Path.relative_to(Path.expand(command.cd || File.cwd!()), plan.workspace.root)
    project = if path == command.id, do: path, else: owning_project(plan.project_paths, path)
    changed? = impacted?(impacted, task, project)
    {changed?, if(changed?, do: impact_reason(impacted, task, project))}
  end

  defp select_decision(true, _, _, _), do: {:force_run, "force requested", :force}

  defp select_decision(_, true, _, _),
    do: {:run, "dependency acquisition required", :preflight}

  defp select_decision(_, _, %{reusable?: false}, _),
    do: {:run, "writer or unrecognized Mix semantics", :unverified}

  defp select_decision(_, _, %{known?: false}, _),
    do: {:run, "inputs could not be established", :unverified}

  defp select_decision(_, _, %{materialized?: false}, _),
    do: {:run, "dependency materialization incomplete", :missing_inputs}

  defp select_decision(_, _, %{outputs?: false}, _),
    do: {:run, "required paths missing", :missing_outputs}

  defp select_decision(_, _, _, {true, true, false, _}),
    do: {:skip, "clean baseline passed; not impacted", :clean_baseline}

  defp select_decision(_, _, _, {true, _, _, _}),
    do: {:skip, "exact passed task state exists", :exact_task_state}

  defp select_decision(_, _, _, {false, _, true, change_reason}),
    do: {:run, change_reason, :impacted}

  defp select_decision(_, _, _, _),
    do: {:run, "missing clean baseline coverage", :missing_clean_baseline}

  defp execute_plans!(plans, store, pipeline, opts, git, fresh_index?) do
    plans = Enum.map(plans, &with_diagnostics/1)

    indexed =
      plans
      |> Enum.with_index()
      |> Enum.flat_map(fn {plan, index} ->
        Enum.map(plan.stages, &{index, plan, &1})
      end)

    # Actual writers can change other projects' observed inputs. Isolate only
    # those stage boundaries, not every task family, and never clear unrelated
    # historical evidence merely because acquisition was attempted.
    outcomes = execute_batches!(indexed, store, opts, [], fresh_index?)

    summaries =
      plans
      |> Enum.with_index()
      |> Enum.map(fn {_plan, index} ->
        records = for {^index, {:executed, _, record}} <- outcomes, do: record
        skips = for {^index, {:skip, _, _}} <- outcomes, do: :skip

        summary = %{
          selected: length(records),
          skipped: length(skips),
          total: length(records) + length(skips),
          executed_results: records
        }

        print_summary!(summary)
      end)

    manifest_written? =
      maybe_write_pipeline!(store, pipeline, plans, outcomes, summaries, opts, git)

    if manifest_written? or executed?(outcomes) or prune_requested?(opts), do: Store.prune!(store)
    summaries
  end

  defp prune_requested?(opts),
    do: Keyword.has_key?(opts, :keep_per_task) or Keyword.has_key?(opts, :keep_manifests)

  defp executed?(outcomes),
    do:
      Enum.any?(outcomes, fn
        {_, {:executed, _, _}} -> true
        _ -> false
      end)

  defp execute_batches!([], _store, _opts, outcomes, _fresh_index?), do: Enum.reverse(outcomes)

  defp execute_batches!(stages, store, opts, outcomes, fresh_index?) do
    # Fully known validation stages can pipeline. A stage containing a
    # possible writer is a boundary, but its proven/possible validations
    # can still share admission. Reclassify after any writer completes.
    {batch, remaining} = Enum.split_while(stages, &validation_stage?/1)

    case {batch, remaining} do
      {[], [entry | rest]} ->
        outcomes = execute_stage!(entry, store, opts, outcomes, fresh_index?)
        execute_batches!(rest, store, opts, outcomes, false)

      {[_ | _], _} ->
        outcomes = append_batch!(batch, store, opts, outcomes, :validation, fresh_index?)
        execute_batches!(remaining, store, opts, outcomes, false)
    end
  end

  defp execute_stage!({_index, _plan, %{commands: []}}, _store, _opts, outcomes, _fresh_index?),
    do: outcomes

  defp execute_stage!({index, plan, stage}, store, opts, outcomes, fresh_index?) do
    [first | rest] = stage.commands
    kind = admission_kind(command_kind(plan, stage, first))

    # Keep an opaque writer alone. Otherwise group contiguous compatible
    # commands, including dynamic candidates; actual semantics are checked
    # before launch and a surprise writer is retried exclusively.
    {group, remaining} =
      if kind == :writer do
        {[first], rest}
      else
        {same, remaining} =
          Enum.split_while(rest, fn command ->
            admission_kind(command_kind(plan, stage, command)) == kind
          end)

        {[first | same], remaining}
      end

    outcomes =
      append_batch!(
        [{index, plan, %{stage | commands: group}}],
        store,
        opts,
        outcomes,
        kind,
        fresh_index?
      )

    execute_stage!({index, plan, %{stage | commands: remaining}}, store, opts, outcomes, false)
  end

  defp append_batch!(batch, store, opts, outcomes, batch_kind, fresh_index?) do
    {error, entries} = run_batch(batch, opts, fresh_index?, batch_kind)
    outcomes = Enum.reverse(entries, outcomes)

    if error do
      # Admission-only failures never enter execute_observed/5. A worker
      # crash may have revoked evidence before reporting its result.
      if executed?(outcomes) or prune_requested?(opts) or
           Enum.any?(outcomes, &match?({_, %Result{failure_kind: :worker_crash}}, &1)),
         do: Store.prune!(store)

      raise error
    end

    outcomes
  end

  defp validation_stage?({_, plan, stage}) do
    not stage.preflight? and
      Enum.all?(stage.commands, &(command_kind(plan, stage, &1) == :validation))
  end

  defp command_kind(plan, stage, command) do
    config = MixWorkspace.task_config(plan.workspace, stage.task)

    aliases =
      if Path.basename(command.command) == "mix" and config.read_only? != true do
        DependencyState.literal_aliases(command.cd || plan.workspace.root, command)
      else
        :unknown
      end

    case ProjectState.semantics(command, config, stage.task, aliases) do
      {kind, _} ->
        kind

      :writer when aliases == :unknown ->
        # Only a recognized command can be a dynamic candidate. Never
        # assume an opaque mapped command or mutating format is a reader.
        case ProjectState.semantics(command, config, stage.task, []) do
          {kind, _} -> {:probe, kind}
          :writer -> :writer
        end

      :writer ->
        :writer
    end
  end

  defp admission_kind({:probe, kind}), do: kind
  defp admission_kind(kind), do: kind

  defp run_batch(batch, opts, cold?, batch_kind) do
    refs = List.to_tuple(batch)
    stages = Enum.map(batch, fn {_, _, stage} -> Map.take(stage, [:commands, :task]) end)

    # Only the first occurrence of a task/project in a cold batch is known
    # to lack historical evidence. Later occurrences still check readiness.
    first =
      Enum.with_index(batch)
      |> Enum.reduce(%{}, fn {{_, _, stage}, number}, acc ->
        Enum.reduce(stage.commands, acc, fn command, acc ->
          Map.put_new(acc, {stage.task, command.id}, number)
        end)
      end)

    policy = %{
      skip: fn number, command ->
        {_, plan, stage} = elem(refs, number)

        first? = cold? and first[{stage.task, command.id}] == number
        ready_skip(plan, stage, command, first?)
      end,
      run: fn number, command, prepared, execute, exclusive? ->
        {_, plan, stage} = elem(refs, number)
        run_command(plan, stage, command, prepared, execute, batch_kind, exclusive?)
      end
    }

    runner = Keyword.put_new(opts[:runner] || [], :fail_fast?, true)

    {error, grouped} =
      case Runner.run(stages, runner, policy) do
        {:ok, grouped} -> {nil, grouped}
        {:error, error, grouped} -> {error, grouped}
      end

    entries =
      Enum.zip(batch, grouped)
      |> Enum.flat_map(fn {{index, _, _}, outcomes} ->
        Enum.map(outcomes, &{index, &1})
      end)

    {error, entries}
  end

  defp ready_skip(plan, stage, command, first?) do
    if not stage.preflight? and (plan.opts[:force] == true or first?) do
      :run
    else
      decision = decision(plan, stage, command)

      if decision.decision == :skip do
        explain(plan, decision)
        {:skip, decision.reason, decision}
      else
        {:run, decision}
      end
    end
  end

  defp run_command(plan, stage, command, prepared, execute, batch_kind, exclusive?) do
    decision = prepared || decision(plan, stage, command)

    cond do
      decision.decision == :skip ->
        explain(plan, decision)
        {:skip, decision.reason, decision}

      # No actual command or evidence mutation has taken place. Let the
      # existing scheduler drain its workers and retry this item alone.
      not exclusive? and batch_kind != :writer and
          not match?({^batch_kind, _}, decision.semantics) ->
        :exclusive

      true ->
        explain(plan, decision)
        execute_observed(plan, stage, command, execute, decision)
    end
  end

  defp execute_observed(plan, stage, command, execute, before) do
    if before.known? and before.reusable? do
      Store.revoke!(plan.store, before.task_state_hash)
    else
      Store.revoke_command!(plan.store, command.id, stage.task, before.command_hash)
    end

    result = execute.()

    status =
      cond do
        Result.failed?(result) -> "failed"
        verified?(plan, stage, command, before) -> "passed"
        true -> "unverified"
      end

    record = persist_result!(plan, stage, result, before, status)
    {:executed, result, record}
  end

  defp verified?(plan, stage, command, %{known?: true, reusable?: true} = before) do
    terminal = observe(plan, stage, command)

    terminal.known? and terminal.reusable? and terminal.materialized? and terminal.outputs? and
      terminal.task_state_hash == before.task_state_hash
  end

  defp verified?(_, _, _, _), do: false

  defp persist_result!(plan, stage, result, decision, status) do
    Store.append_result!(plan.store, %{
      repo_commit: plan.git.commit,
      repo_tree: plan.git.tree,
      dirty: plan.git.dirty?,
      workspace_state_hash: decision.workspace_state_hash,
      project_state_hash: decision.project_task_hash,
      task_state_hash: decision.task_state_hash,
      command_hash: decision.command_hash,
      project_path: result.id,
      task: Atom.to_string(stage.task),
      stage: Atom.to_string(stage.task),
      command: result.command,
      args: result.args,
      cwd: result.cd,
      env_hash: decision.env_hash,
      status: status,
      exit_code: result.exit_code,
      failure_kind: result.failure_kind && Atom.to_string(result.failure_kind),
      failure_reason: result.failure_reason,
      duration_ms: result.duration_ms,
      output_tail: result.output_tail
    })
  end

  defp explain(plan, decision) do
    if plan.opts[:explain], do: print_decision(decision)
  end

  defp workspace_state(workspace, policy, paths) do
    inputs =
      Enum.map(workspace_invalidator_files(policy), fn file ->
        {file, FileFingerprint.path_state(Path.join(workspace.root, file))}
      end)

    tasks =
      Map.new(workspace.tasks, fn {name, config} ->
        {name, Map.drop(config, [:env, :resources])}
      end)

    identity =
      {workspace.root, paths, tasks, workspace.isolation, workspace.inputs,
       normalize_impact_policy(policy), inputs, System.version(), System.otp_release(),
       implementation_identity()}

    {Hash.hash("workspace", identity),
     Enum.all?(inputs, fn {_, value} -> FileFingerprint.known?(value) end)}
  end

  defp implementation_identity do
    Enum.map(
      [__MODULE__, ProjectState, DependencyState, FileFingerprint, Hash, Blitz.ProcessExecution],
      fn module ->
        {module, module.module_info(:md5)}
      end
    )
  end

  defp pipeline_hash(plans, specs, opts, git) do
    workspace_hashes = Enum.map(plans, & &1.workspace_state_hash)
    # A lookup hint only. Actual commands and all current pass identities must
    # be checked before the manifest can avoid scheduling work.
    Hash.hash(
      "pipeline",
      {git.commit, git.tree, workspace_hashes, specs,
       Keyword.drop(opts, [
         :dry_run,
         :force,
         :store_dir,
         :runner,
         :command_mapper,
         :retention,
         :keep_per_task,
         :keep_manifests
       ])}
    )
  end

  defp clean_pipeline?(opts, git) do
    git.repo? and is_binary(git.commit) and is_binary(git.tree) and git.dirty? == false and
      opts[:force] != true and opts[:dry_run] != true and
      not Enum.any?([:base, :head, :changed_files], &Keyword.has_key?(opts, &1))
  end

  defp fast_pipeline(plans, store, digest, opts, git, deadline) do
    if clean_pipeline?(opts, git) and not DependencyState.expired?(deadline) do
      case Store.pipeline_manifest(store, digest) do
        {:ok, manifest} -> verify_manifest(plans, manifest, deadline)
        :error -> :miss
      end
    else
      :miss
    end
  end

  defp verify_manifest(plans, manifest, deadline) do
    expected = MapSet.new(manifest.task_state_hashes)

    total =
      Enum.sum(
        Enum.map(plans, fn plan -> Enum.sum(Enum.map(plan.stages, &length(&1.commands))) end)
      )

    if total == manifest.total_commands do
      verified =
        Enum.reduce_while(plans, {[], MapSet.new()}, fn plan, {summaries, hashes} ->
          verify_manifest_plan(plan, summaries, hashes, expected, deadline)
        end)

      case verified do
        {summaries, ^expected} ->
          {:ok, summaries |> Enum.reverse() |> Enum.map(&print_summary!/1)}

        _ ->
          :miss
      end
    else
      :miss
    end
  end

  defp verify_manifest_plan(plan, summaries, hashes, expected, deadline) do
    commands = for stage <- plan.stages, command <- stage.commands, do: {stage, command}

    case Enum.reduce_while(
           commands,
           hashes,
           &verify_manifest_command(&1, &2, plan, expected, deadline)
         ) do
      :miss ->
        {:halt, :miss}

      found ->
        summary = %{
          selected: 0,
          skipped: length(commands),
          total: length(commands),
          fast_skipped?: true,
          executed_results: []
        }

        {:cont, {[summary | summaries], found}}
    end
  end

  defp verify_manifest_command({stage, command}, seen, plan, expected, deadline) do
    with false <- stage.preflight?,
         false <- DependencyState.expired?(deadline),
         input = observe(plan, stage, command, deadline),
         digest = input.task_state_hash,
         true <- MapSet.member?(expected, digest),
         covered? = input.known? and Store.covered?(plan.store, digest),
         coverage = {covered?, false, false, nil},
         {:skip, _, _} <- select_decision(plan.opts[:force], false, input, coverage) do
      {:cont, MapSet.put(seen, digest)}
    else
      _ -> {:halt, :miss}
    end
  end

  defp maybe_write_pipeline!(store, digest, plans, outcomes, summaries, opts, git) do
    entries =
      Enum.flat_map(outcomes, fn
        {_, {:executed, _, %{status: "passed"} = record}} ->
          [Map.take(record, [:project_path, :task, :task_state_hash, :workspace_state_hash])]

        {_, {:skip, _, %{covered?: true} = decision}} ->
          [
            %{
              project_path: decision.command.id,
              task: Atom.to_string(decision.task),
              task_state_hash: decision.task_state_hash,
              workspace_state_hash: decision.workspace_state_hash
            }
          ]

        _ ->
          []
      end)

    if plans != [] and clean_pipeline?(opts, git) and length(entries) == length(outcomes) and
         length(entries) ==
           Enum.sum(
             Enum.map(plans, fn plan -> Enum.sum(Enum.map(plan.stages, &length(&1.commands))) end)
           ) and
         Enum.all?(entries, &Store.covered?(store, &1.task_state_hash)) and
         Git.metadata(hd(plans).workspace.root) == git do
      hashes = Enum.map(entries, & &1.task_state_hash) |> Enum.uniq() |> Enum.sort()

      Store.write_pipeline_manifest!(store, %{
        pipeline_hash: digest,
        status: "passed",
        total_commands: length(entries),
        task_state_hashes: hashes,
        summaries: Enum.map(summaries, &Map.drop(&1, [:executed_results]))
      })

      workspace_hash = hd(plans).workspace_state_hash

      if Enum.all?(entries, &(&1.workspace_state_hash == workspace_hash)) do
        Store.write_clean_baseline!(store, %{
          workspace_state_hash: workspace_hash,
          repo_commit: git.commit,
          repo_tree: git.tree,
          pipeline_hash: digest,
          entries: entries
        })
      end

      true
    else
      false
    end
  end

  defp impacted_by_task(project_paths, graph, impact_policy, changed) do
    case changed do
      :unknown ->
        all_projects_all_tasks(project_paths, "git state unknown")

      {:ok, []} ->
        %{}

      {:ok, files} ->
        if Enum.any?(files, &workspace_invalidator?(&1, impact_policy)) do
          all_projects_all_tasks(project_paths, "workspace configuration changed")
        else
          build_impacted(files, project_paths, graph, impact_policy)
        end
    end
  end

  defp changed_files(root, opts) do
    result =
      case Keyword.fetch(opts, :changed_files) do
        {:ok, files} -> {:ok, files}
        :error -> Git.changed_files(root, opts)
      end

    case result do
      {:ok, files} -> {:ok, normalize_changed_files(files)}
      :unknown -> :unknown
    end
  end

  defp normalize_changed_files(files) do
    files
    |> Enum.reject(&blitz_store_path?/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp blitz_store_path?(path) do
    path == ".blitz" or String.starts_with?(path, ".blitz/")
  end

  defp build_impacted(files, project_paths, graph, impact_policy) do
    Enum.reduce(files, %{}, &put_file_impacts(&2, &1, project_paths, graph, impact_policy))
  end

  defp put_file_impacts(impacted, file, project_paths, graph, impact_policy) do
    project = owning_project(project_paths, file)

    Enum.reduce(tasks_for_file(file, impact_policy), impacted, fn task, acc ->
      projects = impacted_projects(task, file, project, graph, impact_policy)
      put_task_impacts(acc, task, file, projects)
    end)
  end

  defp put_task_impacts(impacted, task, file, projects) do
    Enum.reduce(projects, impacted, fn project, acc ->
      put_impact(acc, task, project, "changed #{file}")
    end)
  end

  defp impacted_projects(task, file, project, graph, impact_policy) do
    projects =
      if closure_task?(task) and dependency_affecting_file?(file) do
        reverse_closure(graph, [project])
      else
        [project]
      end

    projects
    |> add_aggregate_docs_projects(task, file, impact_policy)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp all_projects_all_tasks(project_paths, reason) do
    Enum.reduce(@all_known_tasks, %{}, fn task, impacted ->
      Enum.reduce(project_paths, impacted, &put_impact(&2, task, &1, reason))
    end)
  end

  defp put_impact(impacted, task, project, reason) do
    Map.update(impacted, task, %{project => reason}, &Map.put(&1, project, reason))
  end

  defp impacted?(impacted, task, project) do
    impacted
    |> Map.get(task, %{})
    |> Map.has_key?(project)
  end

  defp impact_reason(impacted, task, project) do
    impacted
    |> Map.get(task, %{})
    |> Map.get(project, "impacted by change")
  end

  defp add_aggregate_docs_projects(projects, :docs, file, impact_policy) do
    if docs_related_file?(file) do
      projects ++ Keyword.get(impact_policy, :aggregate_docs_projects, [])
    else
      projects
    end
  end

  defp add_aggregate_docs_projects(projects, _task, _file, _impact_policy), do: projects

  defp workspace_invalidator?(file, impact_policy) do
    file in workspace_invalidator_files(impact_policy)
  end

  defp workspace_invalidator_files(impact_policy) do
    [
      "mix.exs",
      ".mix_workspace_ops/sources.tsv",
      "build_support/dependency_resolver.exs",
      "build_support/workspace_contract.exs"
    ]
    |> Kernel.++(Keyword.get(impact_policy, :workspace_invalidators, []))
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp normalize_impact_policy(impact_policy) do
    impact_policy
    |> Keyword.update(:workspace_invalidators, [], fn files ->
      files
      |> Enum.map(&to_string/1)
      |> Enum.uniq()
      |> Enum.sort()
    end)
    |> Enum.sort_by(fn {key, _value} -> key end)
  end

  defp owning_project(project_paths, file) do
    project_paths
    |> Enum.reject(&(&1 == "."))
    |> Enum.sort_by(&byte_size/1, :desc)
    |> Enum.find(".", fn project ->
      file == project or String.starts_with?(file, project <> "/")
    end)
  end

  defp tasks_for_file(file, impact_policy) do
    dependency_tasks_for_file(file, impact_policy) ||
      local_tasks_for_file(file) ||
      @all_known_tasks
  end

  defp dependency_tasks_for_file(file, impact_policy) do
    cond do
      mix_exs_file?(file) -> @all_known_tasks
      mix_lock_file?(file) -> mix_lock_tasks(impact_policy)
      true -> nil
    end
  end

  defp mix_lock_tasks(impact_policy) do
    if Keyword.get(impact_policy, :deps_get_lockfile_self_invalidation, false) do
      [:deps_get, :compile, :test, :dialyzer, :docs]
    else
      [:compile, :test, :dialyzer, :docs]
    end
  end

  defp local_tasks_for_file(file) do
    cond do
      docs_related_file?(file) -> [:docs]
      format_config_file?(file) -> [:format]
      credo_config_file?(file) -> [:credo]
      test_file?(file) -> [:format, :test, :credo]
      elixir_source_file?(file) -> [:format, :compile, :test, :credo, :dialyzer, :docs]
      true -> nil
    end
  end

  defp mix_exs_file?(file), do: String.ends_with?(file, "mix.exs")
  defp mix_lock_file?(file), do: String.ends_with?(file, "mix.lock")

  defp docs_related_file?(file) do
    String.ends_with?(file, ".md") or String.starts_with?(file, ["docs/", "guides/"]) or
      String.contains?(file, "/docs/") or
      String.contains?(file, "/guides/")
  end

  defp format_config_file?(file), do: String.ends_with?(file, ".formatter.exs")
  defp credo_config_file?(file), do: String.ends_with?(file, ".credo.exs")

  defp test_file?(file),
    do: String.starts_with?(file, "test/") or String.contains?(file, "/test/")

  defp elixir_source_file?(file), do: String.ends_with?(file, [".ex", ".exs"])

  defp dependency_affecting_file?(file) do
    String.ends_with?(file, ["mix.exs", "mix.lock", ".ex", ".exs"]) or
      String.contains?(file, "/lib/") or String.contains?(file, "/src/") or
      String.contains?(file, "/priv/") or String.contains?(file, "/config/")
  end

  defp closure_task?(task), do: task in @closure_tasks

  defp reverse_closure(graph, projects) do
    reverse =
      Enum.reduce(graph, %{}, fn {project, deps}, acc ->
        Enum.reduce(deps, acc, fn dep, dep_acc ->
          Map.update(dep_acc, dep, [project], &[project | &1])
        end)
      end)

    do_reverse_closure(reverse, projects, %{})
    |> Map.keys()
    |> Enum.sort()
  end

  defp do_reverse_closure(_reverse, [], seen), do: seen

  defp do_reverse_closure(reverse, [project | rest], seen) do
    if Map.has_key?(seen, project) do
      do_reverse_closure(reverse, rest, seen)
    else
      dependents = Map.get(reverse, project, [])
      do_reverse_closure(reverse, rest ++ dependents, Map.put(seen, project, true))
    end
  end

  defp print_dry_run!(plan) do
    IO.puts("Blitz impact dry-run")
    plan.stages |> Enum.flat_map(& &1.decisions) |> Enum.each(&print_decision/1)
    plan |> summary() |> print_summary!()
  end

  defp print_decision(decision) do
    IO.puts(
      "#{decision.decision} #{decision.task} #{decision.command.id} #{Hash.short(decision.task_state_hash)} source=#{decision.coverage_source} baseline=#{decision.baseline_available?} #{decision.reason}"
    )
  end

  defp summary(%{stages: stages}) do
    decisions = Enum.flat_map(stages, & &1.decisions)

    %{
      selected: Enum.count(decisions, &(&1.decision in [:run, :force_run])),
      skipped: Enum.count(decisions, &(&1.decision == :skip)),
      total: length(decisions)
    }
  end

  defp print_summary!(summary) do
    IO.puts(
      "Blitz impact summary: selected=#{summary.selected} skipped=#{summary.skipped} total=#{summary.total}"
    )

    summary
  end
end
