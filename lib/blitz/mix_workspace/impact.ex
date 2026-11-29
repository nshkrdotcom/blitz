defmodule Blitz.MixWorkspace.Impact do
  @moduledoc """
  Current-input validation evidence for isolated Mix workspace pipelines.

  `plan/4` is advisory. Live runs hold an exclusive local v2 store lease and
  resolve every task at its ready boundary in the common scheduler. A skip
  requires complete current inputs, materialized dependencies and the latest
  passed exact record. Passing evidence is published only after verification.
  This is not a build, PLT or documentation artifact cache.

  Outer options are `:dry_run`, `:force`, `:only_projects`, `:changed_files`,
  `:base`, `:head`, `:store_dir`, `:retention`, `:impact_policy`,
  `:command_mapper`, `:command_mapper_cache_key`, `:runner_opts`, and `:explain`.
  Individual task specifications may override only force, selected projects,
  mapper and mapper key. Runner options use `Blitz.run/2` validation and default
  fail-fast to true. An explicit runner diagnostics choice overrides explain's
  default trace setting. Dry runs perform bounded inspection without creating
  evidence, acquiring a write lease or executing the planned commands.

  Each specification returns its own summary with actual executed/skipped/total
  counts. `executed_results` holds persisted result maps, including non-reusable
  successful executions. A conditional preflight that is not needed has no
  occurrence in those counts. Failures persist actual outcomes and raise
  `Blitz.Error`. V1 evidence, root-clean shortcuts and baseline fallback are not
  read. Opaque callback keys are consumer contracts, not automatic proofs.
  """

  alias Blitz.{MixWorkspace, Resources, Result, Runner}
  alias Blitz.MixWorkspace.{Acquisition, DependencyState, ImpactPolicy, ProjectState}
  alias Blitz.TestState.{FileFingerprint, Git, Hash, Store}

  @type task_spec :: atom() | {atom(), [String.t()]} | {atom(), [String.t()], keyword()}
  @type summary :: %{
          required(:selected) => non_neg_integer(),
          required(:skipped) => non_neg_integer(),
          required(:total) => non_neg_integer(),
          optional(:executed_results) => [map()],
          optional(:deferred) => non_neg_integer()
        }

  @doc "Plan one task without executing commands, acquiring a lease or writing state."
  @spec plan(MixWorkspace.workspace_config(), atom(), [String.t()], keyword()) :: map()
  def plan(config, task, args \\ [], opts \\ []),
    do: plan_internal!(config, task, args, opts, [])

  @doc false
  @spec plan_internal!(
          MixWorkspace.workspace_config(),
          atom(),
          [String.t()],
          keyword(),
          keyword()
        ) ::
          map()
  def plan_internal!(config, task, args, opts, internal_opts) do
    opts = ImpactPolicy.options!(opts)
    workspace = MixWorkspace.load!(config)
    specs = ImpactPolicy.specs!(workspace, [{task, args}], opts)
    store = Store.new(workspace.root, opts)

    plan =
      with_context(workspace, store, opts, internal_opts, fn context ->
        [plan] = specs |> build_plans(context) |> defer_after_writers()
        plan
      end)

    Map.drop(plan, [:entries])
  end

  @doc "Run one task and return its actual per-occurrence summary."
  @spec run!(MixWorkspace.workspace_config(), atom(), [String.t()], keyword()) :: summary()
  def run!(config, task, args \\ [], opts \\ []) when is_atom(task) do
    [summary] = run_many!(config, [{task, args}], opts)
    summary
  end

  @doc "Run task specifications through one scheduler, retaining one summary per spec."
  @spec run_many!(MixWorkspace.workspace_config(), [task_spec()], keyword()) :: [summary()]
  def run_many!(config, task_specs, opts \\ []),
    do: run_many_internal!(config, task_specs, opts, [])

  @doc false
  def run_many_internal!(config, task_specs, opts, internal_opts) do
    opts = ImpactPolicy.options!(opts)
    workspace = MixWorkspace.load!(config)
    specs = ImpactPolicy.specs!(workspace, task_specs, opts)
    store = Store.new(workspace.root, opts)

    if Keyword.get(opts, :dry_run, false) do
      with_context(workspace, store, opts, internal_opts, fn context ->
        specs |> build_plans(context) |> defer_after_writers() |> Enum.map(&dry_summary/1)
      end)
    else
      Store.with_lease(store, fn leased ->
        with_context(workspace, leased, opts, internal_opts, &execute_plans(specs, &1))
      end)
    end
  end

  defp execute_plans(specs, context) do
    planning_started = System.monotonic_time(:millisecond)
    plans = build_plans(specs, context, :live)

    :ets.insert(
      context.memo,
      {:planning_ms, System.monotonic_time(:millisecond) - planning_started}
    )

    {stages, entries} = execution_inputs(plans)
    context = %{context | entries: entries}
    runner_opts = runner_opts(context.opts)

    case Runner.run_with_adapter(stages, runner_opts, __MODULE__, context, context.internal_opts) do
      {:ok, _grouped, outcomes} -> live_summaries(plans, outcomes, runner_opts)
      {:error, error, _grouped, _outcomes} -> raise error
    end
  end

  defp with_context(workspace, store, opts, internal_opts, fun) do
    started = System.monotonic_time(:millisecond)
    memo = :ets.new(:blitz_impact_context, [:set, :public])
    provider = Keyword.get(internal_opts, :provider, Resources)
    ceilings = opts |> Keyword.get(:runner_opts, []) |> Keyword.get(:budget, [])

    capacity =
      if is_nil(store.lease) do
        if is_atom(provider), do: provider.detect(ceilings), else: provider.detect.(ceilings)
      end

    context = %{
      workspace: workspace,
      store: store,
      opts: opts,
      memo: memo,
      counters: memo,
      entries: %{},
      inspection_available?: true,
      internal_opts: internal_opts,
      planning_capacity: capacity,
      git:
        if(store.lease,
          do: %{},
          else: Git.metadata(workspace.root, counters: memo, store_dir: store.root)
        )
    }

    try do
      fun.(context)
    after
      emit_metrics(context, started)
      :ets.delete(memo)
    end
  end

  defp emit_metrics(context, started) do
    keys = [
      :file_opens,
      :file_bytes,
      :tree_visits,
      :git_subprocesses,
      :inspector_subprocesses,
      :planning_ms
    ]

    counters =
      Map.new(keys, fn key ->
        value =
          case :ets.lookup(context.memo, key) do
            [{^key, value}] -> value
            [] -> 0
          end

        {key, value}
      end)

    store_metrics = if context.store.lease, do: Store.metrics(context.store), else: %{}

    fields =
      Map.merge(counters, store_metrics)
      |> Map.put(:elapsed_ms, System.monotonic_time(:millisecond) - started)
      |> Map.put(:prune_observation, :before_teardown)

    case Keyword.get(context.internal_opts, :event_sink) do
      fun when is_function(fun, 2) -> fun.(:impact_metrics, fields)
      pid when is_pid(pid) -> send(pid, {:blitz_event, :impact_metrics, fields})
      _ -> :ok
    end
  end

  defp runner_opts(opts) do
    runner = Keyword.get(opts, :runner_opts, []) |> Keyword.put_new(:fail_fast?, true)
    if opts[:explain], do: Keyword.put_new(runner, :diagnostics, :trace), else: runner
  end

  defp build_plans(specs, context, mode \\ :advisory) do
    specs
    |> Enum.with_index()
    |> Enum.map(fn {{task, args, opts}, spec_index} ->
      projects = ImpactPolicy.selected_projects!(context.workspace, opts[:only_projects])
      config = MixWorkspace.task_config!(context.workspace, task)

      entries =
        Enum.map(projects, &initial_command(context, spec_index, &1, task, args, opts, mode))

      entries =
        if mode == :live do
          entries
        else
          prime_initial_snapshots(entries, context)
          Enum.map(entries, &initial_entry(&1, context))
        end

      conditional = preflight_entries(entries, context, mode, config.preflight?)

      stages =
        [{:deps_get, conditional}, {task, entries}]
        |> Enum.reject(fn {_name, entries} -> entries == [] end)
        |> Enum.map(fn {name, entries} ->
          %{
            task: name,
            commands: Enum.map(entries, & &1.command),
            decisions: Enum.map(entries, & &1.decision),
            entries: entries
          }
        end)

      %{
        workspace: context.workspace,
        store: context.store,
        task: task,
        stages: Enum.map(stages, &Map.drop(&1, [:entries])),
        entries: Enum.map(stages, & &1.entries),
        git: context.git,
        graph: Map.new(entries, &{&1.project, Map.get(&1.state, :local_dependencies, [])}),
        workspace_state_hash:
          Hash.hash("workspace", ImpactPolicy.semantic_workspace(context.workspace, task, opts))
      }
    end)
  end

  defp preflight_entries(_entries, _context, _mode, false), do: []

  defp preflight_entries(entries, context, :live, true),
    do: Enum.map(entries, &live_preflight(&1, context))

  defp preflight_entries(entries, context, _mode, true),
    do: Enum.map(entries, &initial_preflight(&1, context))

  defp initial_command(context, spec_index, project, task, args, opts, mode) do
    original =
      if mode == :live,
        do: MixWorkspace.placeholder_command(context.workspace, project, task, args),
        else: MixWorkspace.command(context.workspace, project, task, args)

    command = if mode == :live, do: original, else: mapped!(original, opts)

    %{
      spec_index: spec_index,
      project: project,
      task: task,
      args: args,
      opts: opts,
      original: original,
      command: command,
      conditional?: false,
      required?: true,
      state: %{status: :unknown, dependency_roots: []},
      decision: nil,
      classification: nil
    }
  end

  # Live scheduling has no provisional evidence decisions. Until a ready
  # observation resolves the scope, an occurrence may be a writer.
  defp live_preflight(dependent, context) do
    original =
      if context.workspace.tasks[:deps_get],
        do: MixWorkspace.placeholder_command(context.workspace, dependent.project, :deps_get, []),
        else: dependent.command

    %{
      dependent
      | task: :deps_get,
        original: original,
        command: original,
        conditional?: true,
        required?: false
    }
    |> Map.put(:dependent, Map.drop(dependent, [:state, :decision, :classification]))
  end

  defp initial_entry(entry, context) do
    state = initial_snapshot(entry, context)
    decision = decide(entry, state, context)
    Map.merge(entry, %{state: state, decision: decision, classification: decision.classification})
  end

  defp initial_preflight(dependent, context) do
    materialization = prerequisites(dependent.command, dependent.state)
    required? = match?({:missing, _}, materialization)
    config = context.workspace.tasks[:deps_get]

    original =
      cond do
        required? -> Acquisition.build!(context.workspace, dependent.command, dependent.state)
        config -> MixWorkspace.command(context.workspace, dependent.project, :deps_get, [])
        true -> dependent.command
      end

    command = if required?, do: mapped!(original, dependent.opts), else: original

    entry = %{
      dependent
      | task: :deps_get,
        original: original,
        command: command,
        conditional?: true,
        required?: required?
    }

    entry = Map.put(entry, :dependent, Map.drop(dependent, [:state, :decision, :classification]))

    decision =
      if required? do
        fetch_state = initial_snapshot(entry, context)
        validate_preflight_scope!(dependent.state, command, fetch_state)

        decide(entry, fetch_state, context)
        |> preflight_decision()
        |> Map.merge(%{
          decision: :run,
          coverage_source: :prerequisite,
          reason: "dependency materialization is required",
          occurrence?: true
        })
      else
        %{
          dependent.decision
          | command: command,
            task: :deps_get,
            decision: :skip,
            reason: prerequisite_reason(materialization),
            coverage_source: :prerequisite
        }
        |> Map.put(:occurrence?, false)
        |> Map.put(:deferred?, match?({:unknown, _}, materialization))
      end

    classification =
      if required?,
        do: decision.classification,
        else: %{kind: :acquisition, task: :deps_get, reusable?: false, reason: nil}

    %{entry | decision: decision, classification: classification}
  end

  defp execution_inputs(plans) do
    pairs =
      Enum.flat_map(plans, fn plan ->
        Enum.zip(plan.stages, plan.entries)
      end)

    stages = Enum.map(pairs, fn {stage, _entries} -> Map.take(stage, [:task, :commands]) end)

    entries =
      pairs
      |> Enum.flat_map(&elem(&1, 1))
      |> Enum.with_index()
      |> Map.new(fn {e, i} -> {i, e} end)

    {stages, entries}
  end

  @doc false
  def conflict(item, context) do
    entry = Map.fetch!(context.entries, item.index)

    %{
      reads: :all,
      writes: :all,
      prepare_read_only?: not opaque_callbacks?(entry, context.workspace)
    }
  end

  @doc false
  def prepared_conflict(_item, metadata, context) do
    scope =
      conflict_scope(metadata.entry, metadata.state, metadata.decision.classification, context)

    if metadata.occurrence? and metadata.decision.decision != :skip,
      do: scope,
      else: %{scope | writes: []}
  end

  defp conflict_scope(entry, state, classification, context) do
    roots = Map.get(state, :dependency_roots, [])
    own = Path.expand(entry.project, context.workspace.root)
    own_roots = Enum.uniq([own, Map.get(state, :root, own)])

    readers =
      Enum.map(Enum.uniq(own_roots ++ roots), &{:root, &1}) ++
        Enum.map(invalidator_paths(context.workspace, entry.opts), &{:file, &1})

    readers =
      if state.status != :ok or Map.get(classification, :unknown_read_scope?, false),
        do: :all,
        else: readers

    opaque_preparation? =
      classification.kind == :opaque_writer or
        opaque_callbacks?(entry, context.workspace)

    writes =
      cond do
        opaque_preparation? ->
          :all

        classification.kind in [:writer, :acquisition] and
            not scoped_writer?(state, classification, own, context.workspace.root) ->
          :all

        classification.kind in [:writer, :acquisition] ->
          Enum.map(own_roots, &{:root, &1})

        true ->
          []
      end

    %{reads: readers, writes: writes, prepare_read_only?: not opaque_preparation?}
  end

  defp scoped_writer?(_state, _classification, own, own), do: false

  defp scoped_writer?(
         %{acquisition_scope: %{owned_paths?: owned?}},
         %{kind: :acquisition},
         _own,
         _root
       ),
       do: owned?

  defp scoped_writer?(_state, %{kind: :acquisition}, _own, _root), do: false
  defp scoped_writer?(state, _classification, _own, _root), do: state.status == :ok

  defp opaque_callbacks?(entry, workspace) do
    entries = [entry | if(entry.conditional?, do: [entry.dependent], else: [])]

    Enum.any?(entries, fn candidate ->
      config = workspace.tasks[candidate.task]
      env = if config, do: config.env
      opaque_env? = (is_function(env) or is_tuple(env)) and is_nil(config.cache_key)

      opaque_mapper? =
        not is_nil(candidate.opts[:command_mapper]) and
          is_nil(candidate.opts[:command_mapper_cache_key])

      (opaque_env? or opaque_mapper?) and not (is_map(config) and config.read_only?)
    end)
  end

  @doc false
  def prepare(item, context) do
    Store.with_worker(context.store, fn store ->
      context = %{context | store: store}
      entry = Map.fetch!(context.entries, item.index)

      if entry.conditional?,
        do: prepare_preflight(entry, context),
        else: prepare_task(entry, context)
    end)
  end

  defp prepare_task(entry, context) do
    entry = refresh_command(entry, context)
    state = ready_snapshot(entry, context)
    metadata = task_metadata(entry, state, context)
    explain(metadata.decision, entry.opts)
    task_preparation(metadata)
  end

  defp task_metadata(entry, state, context) do
    %{entry: entry, state: state, decision: decide(entry, state, context), occurrence?: true}
  end

  defp task_preparation(%{decision: %{decision: :skip}} = metadata), do: {:skip, metadata}

  defp task_preparation(metadata), do: {:run, metadata.entry.command, metadata}

  defp prepare_preflight(entry, context) do
    dependent = refresh_command(entry.dependent, context)
    state = ready_snapshot(dependent, context)
    status = prerequisites(dependent.command, state)

    case status do
      {:missing, _reasons} ->
        original = Acquisition.build!(context.workspace, dependent.command, state)
        command = mapped!(original, entry.opts)
        entry = %{entry | original: original, command: command, required?: true}
        fetch_state = ready_snapshot(entry, context)
        validate_preflight_scope!(state, command, fetch_state)
        decision = decide(entry, fetch_state, context) |> preflight_decision()

        decision = %{
          decision
          | decision: :run,
            coverage_source: :prerequisite,
            reason: "dependency materialization is required"
        }

        metadata = %{
          entry: entry,
          state: fetch_state,
          decision: decision,
          occurrence?: true,
          dependent: dependent,
          required_preflight?: true
        }

        explain(decision, entry.opts)
        {:run, command, metadata}

      _ ->
        metadata = %{
          entry: entry,
          state: state,
          occurrence?: false,
          decision: %{
            decision: :skip,
            classification: %{kind: :acquisition, task: :deps_get, reusable?: false},
            task: :deps_get,
            command: entry.command,
            task_state_hash: nil,
            coverage_source: :prerequisite,
            reason: prerequisite_reason(status)
          }
        }

        if match?({:unknown, _}, status), do: explain(metadata.decision, entry.opts)
        {:skip, prepare_successor(metadata, dependent, status, context)}
    end
  end

  # A no-op prerequisite and a static validation can share one ready
  # observation. The runner retains the successor only under the same read
  # scope, and invalidates it just like any independently prepared command.
  defp prepare_successor(
         %{state: %{status: :ok} = state} = metadata,
         entry,
         {:ok, :present},
         context
       ) do
    config = MixWorkspace.task_config!(context.workspace, entry.task)

    if static_validation?(entry, config) do
      prepared = task_metadata(entry, state, context)

      if reusable_validation?(prepared.decision),
        do: Map.put(metadata, :prepared_successor, task_preparation(prepared)),
        else: metadata
    else
      metadata
    end
  end

  defp prepare_successor(metadata, _entry, _status, _context), do: metadata

  defp static_validation?(entry, config) do
    is_nil(entry.opts[:command_mapper]) and entry.opts[:explain] != true and
      not is_function(config.env) and not is_tuple(config.env) and
      config.required_outputs == [] and
      ImpactPolicy.standard_task(entry.command) in [
        :compile,
        :test,
        :credo,
        :dialyzer,
        :docs,
        :format
      ]
  end

  defp reusable_validation?(%{
         known?: true,
         materialization: {:ok, :present},
         outputs: :none,
         classification: %{kind: :validation, reusable?: true, unknown_read_scope?: false}
       }),
       do: true

  defp reusable_validation?(_decision), do: false

  defp preflight_decision(%{classification: %{kind: :acquisition}} = decision), do: decision

  defp preflight_decision(decision) do
    classification = %{
      decision.classification
      | kind: :opaque_writer,
        reusable?: false,
        reason: "custom acquisition cannot publish standard materialization evidence"
    }

    %{decision | classification: classification}
  end

  defp validate_preflight_scope!(dependent_state, command, fetch_state) do
    command_scope =
      if ImpactPolicy.standard_task(command) == :deps_get,
        do: DependencyState.compatible_acquisition?(dependent_state, command),
        else: :ok

    Enum.each(
      [command_scope, DependencyState.compatible_scopes?(dependent_state, fetch_state)],
      fn
        {:error, reason} -> Mix.raise(reason)
        _known_or_uncertain -> :ok
      end
    )
  end

  @doc false
  def before_command(metadata, context) do
    Store.with_worker(context.store, fn store ->
      context = %{context | store: store}
      revoke_before_attempt!(metadata, context)
      :ok
    end)
  end

  @doc false
  def finish(item, result, metadata, context) do
    Store.with_worker(context.store, fn store ->
      context = %{context | store: store}
      metadata = metadata || fallback_metadata(item, context)

      if not is_nil(result.admission_reason) do
        revoke_before_attempt!(metadata, context)
      end

      finalize(result, metadata, context)
    end)
  end

  defp finalize(result, metadata, context) do
    entry = metadata.entry
    pre = metadata.decision
    # Verify the actual invocation; do not evaluate a callback a second time.
    post_entry = entry
    post_state = fresh_snapshot(post_entry, context)
    post = decide(post_entry, post_state, context, false)
    result = verify_prerequisite(result, metadata, post_state, context)
    result = verify_outputs(result, post)
    {reusable?, key, reason} = reuse_outcome(result, metadata, post, post_state)

    revoke_replaced_key(context.store, pre, key)

    record = result_record(context.store, result, metadata, post_state, reusable?, key, reason)
    git = result_git_metadata(context)
    record = Store.record!(context.store, Map.merge(record, git))
    metadata = Map.put(metadata, :record, record)
    if Result.failed?(result), do: {:error, result, metadata}, else: {:ok, result, metadata}
  end

  defp revoke_replaced_key(store, pre, key) do
    if key && key != pre.task_state_hash && pre.task_state_hash do
      Store.revoke_scope!(store, expected_identity(pre), :unverified)
    end
  end

  defp result_record(store, result, metadata, post_state, reusable?, key, reason) do
    entry = metadata.entry
    pre = metadata.decision

    %{
      workspace_id: store.workspace_id,
      project_path: entry.project,
      task: Atom.to_string(entry.task),
      stage: Atom.to_string(entry.task),
      task_state_hash: key || pre.task_state_hash,
      command_hash: pre.command_hash,
      workspace_state_hash: pre.workspace_state_hash,
      project_state_hash: pre.project_task_hash,
      env_hash: pre.env_hash,
      command: result.command,
      args: result.args,
      cwd: result.cd,
      status: if(Result.failed?(result), do: "failed", else: "passed"),
      reusable: reusable?,
      reuse_reason: reason,
      exit_code: result.exit_code,
      failure_kind: result.failure_kind,
      failure_reason: result.failure_reason,
      admission_reason: result.admission_reason,
      duration_ms: result.duration_ms,
      queue_wait_ms: result.queue_wait_ms,
      output_tail: result.output_tail,
      observation: %{
        before: Map.get(metadata.state, :status),
        after: Map.get(post_state, :status),
        repo_observed: "after_execution"
      },
      repo_commit: nil,
      repo_tree: nil,
      dirty: nil
    }
  end

  defp result_git_metadata(context) do
    # A new Git observation is audit metadata only; no clean-tree authority.
    git =
      if context.inspection_available? and
           (context.opts[:explain] == true or context.store.retention == :audit),
         do:
           Git.metadata(context.workspace.root,
             counters: context.counters,
             store_dir: context.store.root
           ),
         else: %{}

    %{
      repo_commit: Map.get(git, :commit),
      repo_tree: Map.get(git, :tree),
      dirty: Map.get(git, :dirty?)
    }
  end

  defp verify_prerequisite(%Result{failure_kind: nil} = result, metadata, post_state, context) do
    if Map.get(metadata, :required_preflight?, false) or
         metadata.decision.classification.kind == :acquisition do
      {command, state} =
        if Map.get(metadata, :required_preflight?, false) do
          dependent = metadata.dependent
          {dependent.command, fresh_snapshot(dependent, context)}
        else
          {metadata.entry.command, post_state}
        end

      case prerequisites(command, state) do
        {:missing, reasons} ->
          %{
            result
            | failure_kind: :startup_error,
              failure_reason:
                "dependency acquisition exited successfully but required artifacts are missing: #{inspect(reasons)}"
          }

        _ ->
          result
      end
    else
      result
    end
  end

  defp verify_prerequisite(result, _metadata, _post_state, _context), do: result

  defp verify_outputs(%Result{failure_kind: nil} = result, %{outputs: :missing}) do
    %{
      result
      | failure_kind: :startup_error,
        failure_reason: "command succeeded but required outputs are missing or unreadable"
    }
  end

  defp verify_outputs(result, _post), do: result

  defp reuse_outcome(result, metadata, post, post_state) do
    pre = metadata.decision

    cond do
      Result.failed?(result) ->
        {false, pre.task_state_hash, "command failed"}

      not pre.classification.reusable? ->
        {false, pre.task_state_hash, pre.classification.reason}

      pre.classification.kind == :acquisition ->
        acquisition_reuse(metadata, pre, post, post_state)

      stable_validation?(pre, post) ->
        {true, post.task_state_hash, validation_reuse_reason(post.outputs)}

      true ->
        {false, pre.task_state_hash, "inputs changed or became unknown during execution"}
    end
  end

  defp stable_validation?(pre, post),
    do:
      pre.known? and post.known? and is_binary(post.task_state_hash) and
        pre.input_state_hash == post.input_state_hash

  defp validation_reuse_reason(:none), do: "stable validation inputs"
  defp validation_reuse_reason(_outputs), do: "stable validation inputs and required outputs"

  defp acquisition_reuse(metadata, pre, post, post_state) do
    stable_declarations? =
      is_binary(metadata.state[:declaration_stability_hash]) and
        metadata.state[:declaration_stability_hash] == post_state[:declaration_stability_hash]

    stable_command? = is_binary(pre.command_hash) and pre.command_hash == post.command_hash

    if stable_declarations? and stable_command? and post.known? and
         DependencyState.materialization(post_state, metadata.entry.command) == {:ok, :present} do
      {true, post.task_state_hash, "verified post-acquisition materialization"}
    else
      {false, pre.task_state_hash, "acquisition inputs or materialization remain uncertain"}
    end
  end

  defp fallback_metadata(item, context) do
    entry = Map.fetch!(context.entries, item.index)
    state = ready_snapshot(entry, context)
    %{entry: entry, state: state, decision: decide(entry, state, context), occurrence?: true}
  end

  defp revoke_before_attempt!(metadata, context) do
    decision = metadata.decision
    entry = metadata.entry

    cond do
      decision.classification.kind == :opaque_writer ->
        Store.revoke_scope!(context.store, :all, :unverified)
        Store.clear_inspections!(context.store)
        :ets.match_delete(context.memo, {{:mix_inspection, :_}, :_})

      decision.classification.kind in [:writer, :acquisition] ->
        revoke_writer!(metadata, context)

      not decision.known? or not decision.classification.reusable? or decision.outputs != :none ->
        Store.revoke_scope!(
          context.store,
          %{project_path: entry.project, task: Atom.to_string(entry.task)},
          :unverified
        )

      true ->
        :ok
    end

    if decision.task_state_hash && decision.command_hash,
      do: Store.pending!(context.store, expected_identity(decision))

    :ok
  end

  defp revoke_writer!(metadata, context) do
    own = Path.expand(metadata.entry.project, context.workspace.root)

    if scoped_writer?(
         metadata.state,
         metadata.decision.classification,
         own,
         context.workspace.root
       ) do
      # Exact evidence for other projects is checked against their current
      # dependency closure. A scoped writer need not erase unrelated indexes.
      # Revoke the owner's whole scope before attempting any mutation.
      Store.revoke_scope!(context.store, %{project_path: metadata.entry.project}, :unverified)
    else
      Store.revoke_scope!(context.store, :all, :unverified)
    end
  end

  defp decide(entry, state, context, coverage? \\ true) do
    config = MixWorkspace.task_config!(context.workspace, entry.task)

    opts =
      Keyword.put(
        entry.opts,
        :declared_input_paths,
        invalidator_paths(context.workspace, entry.opts)
      )

    classification = ImpactPolicy.classify(entry.command, config, state, opts)
    base = decision_inputs(entry, state, classification, context)
    decision_from_evidence(base, entry, state, context, coverage?)
  end

  defp decision_inputs(entry, state, classification, context) do
    project_hash = project_task_identity(state, classification.task)

    semantic = ImpactPolicy.semantic_workspace(context.workspace, entry.task, entry.opts)
    workspace_hash = Hash.hash("workspace", semantic)

    {command_hash, env_hash} =
      if context.inspection_available? do
        ImpactPolicy.command_identity(entry.command, state)
      else
        {nil, Hash.hash("effective-env", entry.command.env)}
      end

    git_known? =
      context.inspection_available? and
        explicit_git_known?(
          context.workspace.root,
          Keyword.put(entry.opts, :counters, context.counters)
        )

    known? =
      state.status == :ok and git_known? and is_binary(project_hash) and
        is_binary(workspace_hash) and is_binary(command_hash)

    materialization = prerequisites(entry.command, state)

    task_hash =
      if known? do
        Hash.hash("task-state", %{
          workspace: workspace_hash,
          project: project_hash,
          command: command_hash,
          task: entry.task,
          project_path: entry.project
        })
      end

    config = MixWorkspace.task_config!(context.workspace, entry.task)
    outputs = required_outputs(entry.command, config.required_outputs)

    exact_hash = output_task_hash(task_hash, outputs)

    %{
      command: entry.command,
      task: entry.task,
      input_state_hash: task_hash,
      outputs: outputs,
      task_state_hash: exact_hash,
      project_task_hash: project_hash,
      command_hash: command_hash,
      env_hash: env_hash,
      workspace_state_hash: workspace_hash,
      known?: known?,
      classification: classification,
      materialization: materialization,
      occurrence?: true
    }
  end

  defp output_task_hash(task_hash, :none), do: task_hash
  defp output_task_hash(_task_hash, :missing), do: nil

  defp output_task_hash(task_hash, digest) when is_binary(task_hash),
    do: Hash.hash("materialized-task", {task_hash, digest})

  defp output_task_hash(_task_hash, _digest), do: nil

  defp required_outputs(_command, []), do: :none

  defp required_outputs(command, paths) do
    root = command.cd || File.cwd!()

    if Enum.all?(paths, &regular_output?(root, &1)),
      do: output_fingerprint(FileFingerprint.inputs(root, paths)),
      else: :missing
  end

  defp regular_output?(root, path) do
    expanded = Path.expand(path, root)

    with {:ok, %{type: :regular}} <- File.lstat(expanded),
         {:ok, canonical} <- FileFingerprint.canonical_path(expanded) do
      String.starts_with?(canonical, root <> "/")
    else
      _ -> false
    end
  end

  defp output_fingerprint(%{reasons: [], hash: hash, entries: entries}) when is_binary(hash) do
    if Enum.all?(entries, fn {_path, entry} -> entry.status == :present end),
      do: hash,
      else: :missing
  end

  defp output_fingerprint(_observation), do: :missing

  defp project_task_identity(state, task) do
    project_hash = ProjectState.task_hash(state, task)

    if project_hash && state[:aggregate_docs_hash],
      do: Hash.hash("aggregate-project-task", {project_hash, state.aggregate_docs_hash}),
      else: project_hash
  end

  defp decision_from_evidence(base, entry, state, context, coverage?) do
    evidence = evidence(base, context.store, coverage? and entry.opts[:force] != true)

    covered? = match?({:ok, %{status: "passed", reusable: true}}, evidence)

    {impacted?, impact_reason} =
      if coverage? and not covered? and explain_impact?(base, entry, context) do
        impact_reason(entry, state, context)
      else
        {false, nil}
      end

    {decision, reason, source} =
      describe_decision(
        base,
        entry.opts[:force],
        state[:reason],
        covered?,
        {impacted?, impact_reason},
        evidence
      )

    Map.merge(base, %{
      decision: decision,
      reason: reason,
      coverage_source: source,
      covered?: covered?,
      impacted?: impacted?,
      evidence_status: evidence_status(evidence)
    })
  end

  defp explain_impact?(base, entry, context) do
    context.inspection_available? and entry.opts[:force] != true and
      base.known? and base.classification.reusable? and base.materialization == {:ok, :present} and
      (entry.opts[:explain] == true or is_nil(context.store.lease) or
         Keyword.has_key?(entry.opts, :changed_files))
  end

  defp describe_decision(_base, true, _unknown, _covered, _impact, _evidence),
    do: {:force_run, "force requested", :force}

  defp describe_decision(%{known?: false}, _force, unknown, _covered, _impact, _evidence),
    do: {:run, "unknown inputs: #{inspect(unknown || :git_or_command_identity)}", :unknown_inputs}

  defp describe_decision(
         base,
         _force,
         _unknown,
         covered?,
         {impacted?, impact_reason},
         evidence
       ) do
    cond do
      not base.classification.reusable? ->
        {:run, base.classification.reason, :uncacheable}

      base.outputs == :missing ->
        {:run, "required outputs are missing or unreadable", :prerequisite}

      base.materialization != {:ok, :present} ->
        {:run, prerequisite_reason(base.materialization), :prerequisite}

      covered? ->
        {:skip, "exact passed task state exists", :exact_task_state}

      impacted? ->
        {:run, impact_reason, :impacted}

      true ->
        {:run, evidence_reason(evidence), :missing_evidence}
    end
  end

  defp evidence(
         %{
           known?: true,
           task_state_hash: hash,
           classification: %{reusable?: true},
           materialization: {:ok, :present}
         } = base,
         store,
         true
       )
       when is_binary(hash),
       do: Store.lookup(store, expected_identity(base))

  defp evidence(_base, _store, _coverage?), do: {:error, :not_eligible}

  defp evidence_reason({:ok, %{status: status}}), do: "latest exact evidence is #{status}"
  defp evidence_reason({:error, {:file, :enoent}}), do: "missing exact passing evidence"
  defp evidence_reason({:error, reason}), do: "exact evidence is unavailable: #{inspect(reason)}"
  defp evidence_status({:ok, %{status: status}}), do: status
  defp evidence_status({:error, reason}), do: {:unavailable, reason}

  @doc false
  def expected_identity(decision) do
    %{
      task_state_hash: decision.task_state_hash,
      project_path: decision.command.id,
      task: Atom.to_string(decision.task),
      command_hash: decision.command_hash
    }
  end

  defp mapped!(original, opts) do
    command = ImpactPolicy.map_command(original, opts)

    if Path.expand(command.cd || File.cwd!()) != Path.expand(original.cd),
      do: raise(ArgumentError, "command_mapper must preserve the project working directory")

    command
  end

  defp refresh_command(entry, context) do
    original =
      if entry.conditional? do
        entry.original
      else
        MixWorkspace.command(context.workspace, entry.project, entry.task, entry.args)
      end

    %{entry | original: original, command: mapped!(original, entry.opts)}
  end

  defp initial_snapshot(entry, context) do
    key = initial_snapshot_key(entry, context)

    case :ets.lookup(context.memo, key) do
      [{^key, state}] ->
        state

      [] ->
        state = fresh_snapshot(entry, context, planning_capacity: context.planning_capacity)
        :ets.insert(context.memo, {key, state})
        state
    end
  end

  defp initial_snapshot_key(entry, context) do
    inspection = inspection_command(entry)

    {:initial_snapshot, entry.project, inspection.command, entry.command.env, inspection.args,
     invalidator_paths(context.workspace, entry.opts)}
  end

  defp prime_initial_snapshots(entries, context) do
    missing = Enum.reject(entries, &:ets.member(context.memo, initial_snapshot_key(&1, context)))

    case missing do
      [] ->
        :ok

      [first | _] ->
        commands = Map.new(missing, &{&1.project, &1.command})

        originals =
          Map.new(missing, fn entry ->
            {entry.project, inspection_command(entry)}
          end)

        opts = [
          commands: commands,
          inspection_command: originals,
          store_dir: context.store.root,
          inspection_store: context.store,
          inspection_inputs: inspection_inputs(first.opts),
          memo: context.memo,
          counters: context.counters,
          planning_capacity: context.planning_capacity,
          workspace_invalidators: invalidator_paths(context.workspace, first.opts)
        ]

        opts = Keyword.merge(opts, advisory_inspection_opts(context))
        states = ProjectState.snapshot_all(context.workspace, opts)

        Enum.each(missing, fn entry ->
          state = add_aggregate_docs(Map.fetch!(states, entry.project), entry, context, opts)
          :ets.insert(context.memo, {initial_snapshot_key(entry, context), state})
        end)
    end
  end

  defp ready_snapshot(entry, context), do: fresh_snapshot(entry, context)

  defp fresh_snapshot(entry, context, extra_opts \\ [])

  defp fresh_snapshot(entry, %{inspection_available?: false}, _extra_opts) do
    %{
      status: :unknown,
      reason: :inspection_capacity_unavailable,
      aliases: [],
      dependency_roots: [],
      project_path: entry.project,
      materialization: {:unknown, :inspection_unavailable}
    }
  end

  defp fresh_snapshot(entry, context, extra_opts) do
    original = inspection_command(entry)

    opts =
      [
        store_dir: context.store.root,
        inspection_store: context.store,
        inspection_inputs: inspection_inputs(entry.opts),
        workspace_invalidators: invalidator_paths(context.workspace, entry.opts),
        memo: context.memo,
        counters: context.counters,
        inspection_command: original
      ]
      |> Keyword.merge(extra_opts)
      |> Keyword.merge(advisory_inspection_opts(context))

    state = ProjectState.snapshot(context.workspace, entry.command, opts)
    add_aggregate_docs(state, entry, context, opts)
  end

  # An internal advisory caller may supply the same observation boundary as
  # ProjectState.snapshot/3. Live evidence can only use the real inspector.
  defp advisory_inspection_opts(%{store: %{lease: nil}, internal_opts: opts}),
    do: Keyword.take(opts, [:inspector])

  defp advisory_inspection_opts(_context), do: []

  defp inspection_command(entry) do
    original =
      if Path.basename(entry.command.command) == "mix", do: entry.command, else: entry.original

    %{original | env: entry.command.env, cd: entry.command.cd}
  end

  defp add_aggregate_docs(state, entry, context, opts) do
    policy = ImpactPolicy.policy!(Keyword.get(entry.opts, :impact_policy, []))
    aggregate? = entry.task == :docs and entry.project in policy[:aggregate_docs_projects]

    if aggregate? do
      commands =
        Map.new(MixWorkspace.project_paths(context.workspace), fn project ->
          {project, MixWorkspace.command(context.workspace, project, :docs, entry.args)}
        end)

      # Live preparation already holds the scheduler's inspection reservation.
      # Keep its aggregate walk serial instead of inventing a host observation.
      aggregate_opts =
        opts
        |> Keyword.put(:commands, commands)
        |> Keyword.put(:inspection_command, commands)
        |> Keyword.put(:serial_planning?, not is_nil(context.store.lease))

      states = ProjectState.snapshot_all(context.workspace, aggregate_opts)
      hashes = states |> Enum.map(fn {id, value} -> {id, value[:docs_hash]} end) |> Enum.sort()
      known? = Enum.all?(states, fn {_id, value} -> value.status == :ok end)
      aggregate_hash = Hash.hash("aggregate-docs", hashes)

      if known?,
        do:
          state
          |> Map.put(:docs_hash, aggregate_hash)
          |> Map.put(:aggregate_docs_hash, aggregate_hash),
        else: %{state | status: :unknown, reason: :aggregate_docs_unknown}
    else
      state
    end
  end

  defp prerequisites(command, state) do
    if ImpactPolicy.standard_task(command) do
      Acquisition.materialization(command, state)
    else
      # Explicit keyed custom validation contracts own their prerequisites.
      if state.status == :ok, do: {:ok, :present}, else: {:unknown, state[:reason]}
    end
  end

  defp prerequisite_reason({:ok, :present}), do: "no dependency preflight needed"

  defp prerequisite_reason({:missing, reasons}),
    do: "missing dependency materialization: #{inspect(reasons)}"

  defp prerequisite_reason({:unknown, reason}), do: "bootstrap uncertainty: #{inspect(reason)}"

  defp inspection_inputs(opts),
    do: ImpactPolicy.policy!(Keyword.get(opts, :impact_policy, []))[:inspection_inputs]

  defp invalidator_paths(workspace, opts) do
    policy = ImpactPolicy.policy!(Keyword.get(opts, :impact_policy, []))

    ["mix.exs" | policy[:workspace_invalidators]]
    |> Enum.map(&Path.expand(&1, workspace.root))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp explicit_git_known?(root, opts) do
    if opts[:base] || opts[:head], do: match?({:ok, _}, Git.changed_files(root, opts)), else: true
  end

  defp impact_reason(entry, state, context) do
    changes =
      case Keyword.fetch(entry.opts, :changed_files) do
        {:ok, files} ->
          {:ok, files}

        :error ->
          Git.changed_files(
            context.workspace.root,
            Keyword.put(entry.opts, :counters, context.counters)
          )
      end

    case changes do
      {:ok, files} ->
        absolute = Enum.map(files, &Path.expand(&1, context.workspace.root))
        invalidators = invalidator_paths(context.workspace, entry.opts)

        roots = [
          Path.expand(entry.project, context.workspace.root)
          | Map.get(state, :dependency_roots, [])
        ]

        file =
          Enum.find(absolute, fn file ->
            file in invalidators or Enum.any?(roots, &within?(file, &1))
          end)

        if file,
          do: {true, "changed #{Path.relative_to(file, context.workspace.root)}"},
          else: {false, nil}

      _ ->
        {true, "change inspection unknown; current exact inputs still required"}
    end
  end

  defp within?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  defp defer_after_writers(plans) do
    {plans, _writer?} =
      Enum.map_reduce(plans, false, fn plan, prior_writer? ->
        {stages, writer?} = Enum.map_reduce(plan.stages, prior_writer?, &defer_stage/2)
        {%{plan | stages: stages}, writer?}
      end)

    plans
  end

  defp defer_stage(stage, earlier_writer?) do
    decisions =
      Enum.map(stage.decisions, fn decision ->
        if earlier_writer? and decision.occurrence?,
          do: Map.put(decision, :deferred?, true),
          else: decision
      end)

    stage_writer? =
      Enum.any?(decisions, fn decision ->
        decision.occurrence? and decision.decision != :skip and
          decision.classification.kind in [:writer, :opaque_writer, :acquisition]
      end)

    {%{stage | decisions: decisions}, earlier_writer? or stage_writer?}
  end

  defp dry_summary(plan) do
    IO.puts("Blitz impact dry-run (provisional): #{plan.task}; store=#{plan.store.root}")
    decisions = Enum.flat_map(plan.stages, & &1.decisions)
    Enum.each(decisions, &print_decision/1)
    actual = Enum.filter(decisions, & &1.occurrence?)

    summary = %{
      selected: Enum.count(actual, &(&1.decision != :skip)),
      skipped: Enum.count(actual, &(&1.decision == :skip and not Map.get(&1, :deferred?, false))),
      total: length(actual),
      deferred: Enum.count(decisions, &Map.get(&1, :deferred?, false))
    }

    print_summary(summary)
    summary
  end

  defp live_summaries(plans, outcomes, runner_opts) do
    Enum.with_index(plans)
    |> Enum.map(fn {_plan, index} ->
      actual =
        outcomes
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.map(&elem(&1, 1))
        |> Enum.filter(fn outcome ->
          meta = outcome[:metadata]

          is_map(meta) and is_map(meta[:entry]) and meta.entry.spec_index == index and
            Map.get(meta, :occurrence?, false) and outcome.status != :blocked
        end)

      records = for %{metadata: %{record: record}} <- actual, do: record

      selected = Enum.count(actual, &(&1.status == :executed))
      skipped = Enum.count(actual, &(&1.status == :skipped))

      summary = %{
        selected: selected,
        skipped: skipped,
        total: selected + skipped,
        executed_results: records
      }

      if Keyword.get(runner_opts, :announce?, true), do: print_summary(summary)
      summary
    end)
  end

  defp explain(decision, opts), do: if(opts[:explain], do: print_decision(decision))

  defp print_decision(decision) do
    deferred =
      if Map.get(decision, :deferred?, false), do: " provisional-after-predecessor", else: ""

    IO.puts(
      "#{decision.decision} #{decision.task} #{decision.command.id} #{Hash.short(decision.task_state_hash)} source=#{decision.coverage_source} #{decision.reason}#{deferred}"
    )
  end

  defp print_summary(summary) do
    IO.puts(
      "Blitz impact summary: selected=#{summary.selected} skipped=#{summary.skipped} total=#{summary.total}"
    )
  end
end
