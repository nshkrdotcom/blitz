defmodule Blitz.MixWorkspace.Impact do
  @moduledoc """
  Current-input validation evidence for isolated Mix workspace pipelines.

  `plan/4` is advisory. Live runs hold an exclusive local v3 store ownership and
  resolve every task at its ready boundary in the common scheduler. A skip
  requires complete current inputs, materialized dependencies and the latest
  passed exact record. Passing evidence is published only after verification.
  This is not a build, PLT or documentation artifact cache.

  Outer options are `:dry_run`, `:force`, `:only_projects`, `:changed_files`,
  `:base`, `:head`, `:store_dir`, `:impact_policy`,
  `:command_mapper`, `:command_mapper_cache_key`, `:runner_opts`, and `:explain`.
  Individual task specifications may override only force, selected projects,
  mapper and mapper key. Runner options use `Blitz.run/2` validation and default
  fail-fast to true. An explicit runner diagnostics choice overrides explain's
  default trace setting. Dry runs consult existing observations without starting an inspector, creating
  evidence, acquiring a write ownership or executing planned commands.

  Each specification returns its own summary with actual executed/skipped/total
  counts. `executed_results` holds in-memory result maps, including non-reusable
  successful executions. A conditional preflight that is not needed has no
  occurrence in those counts. Failures persist actual outcomes and raise
  `Blitz.Error`. V1/v2 evidence, root-clean shortcuts and baseline fallback are not
  read. Opaque callback keys are consumer contracts, not automatic proofs.
  """

  alias Blitz.{LocalLock, MixWorkspace, Resources, Result, Scheduler}

  alias Blitz.MixWorkspace.{
    Acquisition,
    DependencyState,
    ImpactPolicy,
    Environment,
    MixInspector,
    ProjectState
  }

  alias Blitz.TestState.{FileFingerprint, Git, Hash, Observation, Store}

  @type task_spec :: atom() | {atom(), [String.t()]} | {atom(), [String.t()], keyword()}
  @type summary :: %{
          required(:selected) => non_neg_integer(),
          required(:skipped) => non_neg_integer(),
          required(:total) => non_neg_integer(),
          optional(:executed_results) => [map()],
          optional(:deferred) => non_neg_integer()
        }

  @doc "Plan one task without executing commands, acquiring ownership or writing state."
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
      Store.with_owner(store, fn leased ->
        with_context(workspace, leased, opts, internal_opts, &execute_plans(specs, &1))
      end)
    end
  end

  @doc false
  def run_workspace!(config, task, args, runner_opts) do
    opts = ImpactPolicy.options!(force: true, runner_opts: runner_opts)
    workspace = MixWorkspace.load!(config)
    specs = ImpactPolicy.specs!(workspace, [{task, args}], opts)
    store = Store.new(workspace.root, opts)
    with_context(workspace, store, opts, [], &execute_plans(specs, &1), :ordinary)
  end

  defp execute_plans(specs, context) do
    planning_started = System.monotonic_time(:millisecond)
    plans = build_plans(specs, context, :live)

    :ets.insert(
      context.memo,
      {:planning_ms, System.monotonic_time(:millisecond) - planning_started}
    )

    {_stages, entries} = execution_inputs(plans)
    runner_opts = runner_opts(context.opts)

    {reuse?, internal} = Keyword.pop(context.internal_opts, :reuse_inspector?, false)

    scheduler = Scheduler.start(self(), runner_opts, Keyword.delete(internal, :inspector))
    session = if reuse?, do: LocalLock.new_table(:blitz_inspector_session)
    if session, do: :ets.insert(context.memo, {:inspector_session_table, session})

    try do
      outcomes = coordinate(entries, scheduler, context, runner_opts)
      if context.ordinary?, do: :ok, else: live_summaries(plans, outcomes, runner_opts)
    after
      try do
        if session, do: Blitz.MixWorkspace.InspectorSession.close(session)
      after
        Scheduler.close(scheduler)
        if session, do: LocalLock.delete_table(session)
      end
    end
  end

  # The invocation owner is the only semantic state machine and publisher.
  # Preparation may inspect inline under a combined reservation.
  # Otherwise it releases its reservation before separate inspection admission.
  defp coordinate(entries, scheduler, context, opts) do
    {items, _previous} =
      entries
      |> Enum.sort()
      |> Enum.map_reduce(%{}, fn {index, entry}, previous ->
        config = MixWorkspace.task_config!(context.workspace, entry.task)
        static? = static_command?(entry, config)

        scope =
          if static? and declared_reader?(entry, config),
            do: %{reads: :all, writes: []},
            else: %{reads: :all, writes: :all}

        item = %{
          index: index,
          entry: entry,
          predecessor: previous[entry.project],
          phase: :waiting,
          scope: scope,
          prerequisites: [],
          prerequisite_done?: false,
          resolved?: static?
        }

        {{index, item}, Map.put(previous, entry.project, index)}
      end)

    state = %{
      items: Map.new(items),
      item_order: Enum.map(items, &elem(&1, 0)),
      jobs: %{},
      inspections: %{},
      inspection_queue: :queue.new(),
      inspection_active?: false,
      reuse_inspector?: context.internal_opts[:reuse_inspector?] == true,
      outcomes: %{},
      results: [],
      failed?: false,
      fail_fast?: Keyword.get(opts, :fail_fast?, true),
      scheduler: scheduler,
      context: context
    }

    state = ready_loop(state)

    if Enum.any?(state.results, &Result.failed?/1),
      do: raise(Blitz.Error.new(Enum.reverse(state.results)))

    state.outcomes
  end

  defp ready_loop(state) do
    previous_items = state.items
    state = advance_ready(state)

    if map_size(state.jobs) == 0 do
      cond do
        Enum.all?(state.items, fn {_, item} -> item.phase in [:done, :blocked] end) -> state
        state.items != previous_items -> ready_loop(state)
        true -> raise("workspace readiness stalled")
      end
    else
      await_ready(state, state.items != previous_items)
    end
  end

  defp await_ready(state, changed?) do
    receive do
      {:started, pid, _ref} when pid == state.scheduler.pid ->
        # Admission does not change semantic state. Preserve a follow-up sweep
        # when the previous sweep changed items (including earlier indexes).
        if changed?, do: ready_loop(state), else: await_ready(state, false)

      {:completed, pid, ref, outcome} when pid == state.scheduler.pid ->
        {job, jobs} = Map.pop!(state.jobs, ref)
        state = settle(%{state | jobs: jobs}, job, outcome)
        Scheduler.acknowledge(state.scheduler, ref)
        ready_loop(state)

      {:DOWN, monitor, :process, pid, reason} = message
      when monitor == state.scheduler.monitor and pid == state.scheduler.pid ->
        send(self(), message)
        exit({:scheduler_crash, reason})
    end
  end

  defp advance_ready(state) do
    Enum.reduce(state.item_order, state, fn index, acc -> advance_item(acc, acc.items[index]) end)
  end

  defp advance_item(state, %{phase: phase}) when phase in [:done, :blocked], do: state

  defp advance_item(%{failed?: true, fail_fast?: true} = state, %{phase: phase} = item)
       when phase in [:waiting, :prepared, :awaiting_inspection],
       do: put_item(state, %{item | phase: :blocked})

  defp advance_item(state, %{phase: :waiting} = item) do
    cond do
      predecessor_failed?(state, item) ->
        put_item(state, %{item | phase: :blocked})

      predecessor_done?(state, item) and preparation_ready?(state, item) ->
        enqueue_preparation(state, item)

      true ->
        state
    end
  end

  defp advance_item(state, %{phase: :prepared} = item) do
    if command_ready?(state, item), do: launch_prepared(state, item), else: state
  end

  defp advance_item(state, _item), do: state

  defp enqueue_preparation(state, %{resolved?: true} = item) do
    context = state.context
    enqueue_local(state, item, :prepare, fn -> prepare_task(item.entry, item, context) end)
  end

  defp enqueue_preparation(state, item) do
    context = state.context
    enqueue_local(state, item, :resolve, fn -> refresh_command(item.entry, context) end)
  end

  defp predecessor_done?(_state, %{predecessor: nil}), do: true

  defp predecessor_done?(state, item),
    do:
      state.items[item.predecessor].phase == :done and
        state.outcomes[item.predecessor].status in [:executed, :skipped]

  defp predecessor_failed?(_state, %{predecessor: nil}), do: false

  defp predecessor_failed?(state, item),
    do:
      state.items[item.predecessor].phase == :blocked or
        (state.items[item.predecessor].phase == :done and
           state.outcomes[item.predecessor].status == :failed)

  defp preparation_ready?(state, item) do
    opaque? = opaque_callbacks?(item.entry, state.context.workspace)

    Enum.all?(state.items, fn {index, other} ->
      preparation_compatible?(item, index, other, opaque?)
    end) and
      (not opaque? or
         Enum.all?(state.items, fn {index, other} ->
           index >= item.index or other.phase in [:done, :blocked]
         end))
  end

  defp preparation_compatible?(item, index, other, opaque?) do
    index == item.index or other.phase in [:done, :blocked, :waiting] or
      (not opaque? and not executing_or_verifying?(other)) or
      (not opaque? and not intersects?(other.scope.writes, item.scope.reads))
  end

  defp executing_or_verifying?(item),
    do: item.phase in [:command, :verify] or item[:resume_phase] == :verify

  defp command_ready?(state, item) do
    Enum.all?(state.items, fn {index, other} -> command_compatible?(state, item, index, other) end)
  end

  defp command_compatible?(_state, item, index, _other) when index == item.index, do: true

  defp command_compatible?(_state, _item, _index, %{phase: phase})
       when phase in [:done, :blocked],
       do: true

  defp command_compatible?(state, item, index, %{phase: :waiting} = other),
    do:
      index > item.index or not predecessor_done?(state, other) or
        not scopes_conflict?(item.scope, other.scope)

  defp command_compatible?(_state, item, index, %{phase: :prepared}) when index > item.index,
    do: true

  defp command_compatible?(_state, item, index, %{phase: phase} = other)
       when phase in [:preparing, :awaiting_inspection] and index > item.index do
    if other[:resume_phase] == :verify,
      do: not scopes_conflict?(item.scope, other.scope),
      else: not intersects?(item.scope.writes, other.scope.reads)
  end

  defp command_compatible?(_state, item, _index, other),
    do: not scopes_conflict?(item.scope, other.scope)

  defp scopes_conflict?(a, b),
    do:
      intersects?(a.writes, b.reads) or intersects?(b.writes, a.reads) or
        intersects?(a.writes, b.writes)

  defp intersects?([], _), do: false
  defp intersects?(_, []), do: false
  defp intersects?(:all, _), do: true
  defp intersects?(_, :all), do: true

  defp intersects?(a, b),
    do:
      Enum.any?(a, fn {_, x} -> Enum.any?(b, fn {_, y} -> within?(x, y) or within?(y, x) end) end)

  defp aggregate_inspection?(%{entry: %{task: :docs} = entry}) do
    policy = ImpactPolicy.policy!(Keyword.get(entry.opts, :impact_policy, []))
    entry.project in policy[:aggregate_docs_projects]
  end

  defp aggregate_inspection?(_item), do: false

  defp put_item(state, item), do: %{state | items: Map.put(state.items, item.index, item)}

  defp enqueue_local(state, item, phase, work, resumed \\ %{}, force_dispatch? \\ false) do
    inline? =
      phase in [:prepare, :verify] and
        not force_dispatch? and
        not state.reuse_inspector? and
        map_size(resumed) == 0 and
        not aggregate_inspection?(item)

    ref = make_ref()

    job = %{
      kind: phase,
      index: item.index,
      work: work,
      resumed: resumed,
      inline?: inline?
    }

    profile_job(state.context, item, phase, ref)

    :ok =
      Scheduler.submit(state.scheduler, ref, %{
        id: item.entry.project,
        resources: %{
          cpu: 1,
          memory_mib: if(inline?, do: 448, else: 64),
          priority: if(phase == :verify, do: 1, else: 0)
        },
        work: fn ->
          Process.put(:blitz_inline_inspection?, inline?)
          Process.put(:blitz_pending_inspections, [])
          Process.put(:blitz_resumed_inspections, resumed)

          value =
            try do
              {:value, work.()}
            catch
              :throw, {:inspection_required, request} -> {:inspection, request}
            end

          {value, Process.get(:blitz_pending_inspections, [])}
        end
      })

    phase = if phase in [:prepare, :resolve], do: :preparing, else: :verify
    state = put_item(state, %{item | phase: phase} |> Map.delete(:resume_phase))
    %{state | jobs: Map.put(state.jobs, ref, job)}
  end

  defp launch_prepared(state, item) do
    metadata = item.metadata

    if metadata.decision.decision == :skip do
      finish_occurrence(state, item, %{status: :skipped, metadata: metadata}, nil)
    else
      unless state.context.ordinary? do
        profile_span(state.context, :pending_publication, profile_item(item), fn ->
          revoke_before_attempt!(metadata, state.context)
        end)
      end

      state = invalidate_scope(state, item)
      ref = make_ref()

      command =
        Environment.execution_command(metadata.entry.command,
          inherited_env: state.context.inherited_env
        )

      profile_job(state.context, item, :command, ref)

      :ok =
        Scheduler.submit(state.scheduler, ref, %{
          command: command,
          stage: metadata.entry.spec_index
        })

      state = put_item(state, %{item | phase: :command})
      %{state | jobs: Map.put(state.jobs, ref, %{kind: :command, index: item.index})}
    end
  end

  defp invalidate_scope(state, %{scope: %{writes: []}}), do: state

  defp invalidate_scope(state, item) do
    roots =
      if item.scope.writes == :all, do: :all, else: Enum.map(item.scope.writes, &elem(&1, 1))

    Observation.invalidate([observation_cache: state.context.memo], roots)
    # A fresh reply is invocation-local, never a second authoritative cache.
    # Drop replies in the actual mutation scope before any subsequent reads.
    for {{:inspection_reply, identity}, _, root} <-
          :ets.match_object(state.context.memo, {{:inspection_reply, :_}, :_, :_}),
        roots == :all or Enum.any?(roots, &(within?(root, &1) or within?(&1, root))) do
      :ets.delete(state.context.memo, {:inspection_reply, identity})
    end

    Enum.reduce(state.items, state, fn {index, other}, acc ->
      if index != item.index and other.phase == :prepared and
           scopes_conflict?(item.scope, other.scope),
         do: put_item(acc, %{other | phase: :waiting}),
         else: acc
    end)
  end

  defp settle(state, %{kind: :inspection, request: request}, outcome) do
    {waiters, inspections} = Map.pop!(state.inspections, request.identity)
    state = %{state | inspections: inspections}

    result =
      case outcome do
        {:ok, result} -> result
        other -> {:unknown, {:inspection_job, other}}
      end

    Observation.invalidate([observation_cache: state.context.memo], [
      request.root | List.wrap(request.opts[:workspace_invalidators])
    ])

    :ets.insert(
      state.context.memo,
      {{:inspection_reply, request.identity}, result, request.root}
    )

    {slot, _key, _before} = request.identity

    waiters
    |> Enum.reduce(state, fn job, acc ->
      item = acc.items[job.index]
      profile_event(acc.context, :inspection_resumed, profile_phase(item, job.kind))
      resumed = Map.put(job.resumed, slot, true)

      if acc.failed? and acc.fail_fast?,
        do: put_item(acc, %{item | phase: :blocked}),
        else: enqueue_local(acc, item, job.kind, job.work, resumed)
    end)
    |> next_inspection()
  end

  defp settle(state, %{kind: :command, index: index}, {:ok, %Result{} = result}) do
    item = state.items[index]
    state = invalidate_scope(state, item)
    metadata = item.metadata

    if needs_verification?(result, metadata, state.context) and
         not (state.failed? and state.fail_fast?) do
      context = state.context
      enqueue_local(state, item, :verify, fn -> verify_result(result, metadata, context) end)
    else
      reason =
        if Result.failed?(result),
          do: "command failed",
          else: "not reusable or verification canceled"

      publish_result(
        state,
        item,
        {result, metadata.state, false, metadata.decision.task_state_hash, reason}
      )
    end
  end

  defp settle(state, %{kind: :command, index: index}, :canceled),
    do: put_item(state, %{state.items[index] | phase: :blocked})

  defp settle(state, job, {:ok, {{:inspection, request}, records}}) do
    state = publish_inspections(state, records)
    item = state.items[job.index]

    if state.failed? and state.fail_fast? do
      put_item(state, %{item | phase: :blocked})
    else
      profile_event(state.context, :inspection_wait, profile_phase(item, job.kind))

      state =
        put_item(state, %{item | phase: :awaiting_inspection} |> Map.put(:resume_phase, job.kind))

      case Map.fetch(state.inspections, request.identity) do
        {:ok, waiters} ->
          %{state | inspections: Map.put(state.inspections, request.identity, [job | waiters])}

        :error ->
          state = %{state | inspections: Map.put(state.inspections, request.identity, [job])}

          if state.reuse_inspector? and state.inspection_active? do
            %{
              state
              | inspection_queue:
                  :queue.in({item.index, job.kind, request}, state.inspection_queue)
            }
          else
            submit_inspection(state, item.index, job.kind, request)
          end
      end
    end
  end

  defp settle(state, %{kind: :resolve, index: index}, {:ok, {{:value, entry}, []}}) do
    item = state.items[index]
    config = MixWorkspace.task_config!(state.context.workspace, entry.task)
    scope = if declared_reader?(entry, config), do: %{item.scope | writes: []}, else: item.scope

    put_item(
      state,
      %{item | entry: entry, phase: :waiting, scope: scope} |> Map.put(:resolved?, true)
    )
  end

  defp settle(state, %{kind: :prepare, index: index}, {:ok, {{:value, prepared}, records}}) do
    state = publish_inspections(state, records)
    item = state.items[index]

    metadata =
      case prepared do
        {:skip, metadata} -> metadata
        {:run, _command, metadata} -> metadata
        {:acquire, _command, metadata} -> metadata
      end

    scope =
      conflict_scope(
        metadata.entry,
        metadata.state,
        metadata.decision.classification,
        state.context
      )

    scope = if metadata.decision.decision == :skip, do: %{scope | writes: []}, else: scope
    put_item(state, item |> Map.merge(%{phase: :prepared, metadata: metadata, scope: scope}))
  end

  defp settle(state, %{kind: :verify, index: index}, {:ok, {{:value, value}, records}}) do
    state = publish_inspections(state, records)
    value = if state.failed? and state.fail_fast?, do: put_elem(value, 2, false), else: value
    publish_result(state, state.items[index], value)
  end

  defp settle(_state, _job, {:error, {:raised, :error, %ArgumentError{} = error, stack}}),
    do: reraise(error, stack)

  defp settle(state, %{inline?: true} = job, {:error, {reason, _message}})
       when reason in [
              :explicit_memory_ceiling,
              :estimated_memory_infeasible,
              :memory_headroom_timeout,
              :memory_telemetry_timeout
            ] do
    item = state.items[job.index]

    if state.failed? and state.fail_fast? do
      put_item(state, %{item | phase: :blocked})
    else
      enqueue_local(state, item, job.kind, job.work, job.resumed, true)
    end
  end

  defp settle(state, %{index: index}, :canceled),
    do: put_item(state, %{state.items[index] | phase: :blocked})

  defp settle(state, %{index: index} = job, outcome) do
    item = state.items[index]
    command = if item[:metadata], do: item.metadata.entry.command, else: item.entry.command

    result =
      Result.startup_error(
        command,
        0,
        [],
        "workspace #{job.kind} failed: #{job_failure_reason(outcome)}"
      )

    metadata = item[:metadata] || %{entry: item.entry, occurrence?: true}
    finish_occurrence(state, item, %{status: :failed, metadata: metadata}, result)
  end

  defp job_failure_reason({:error, {:raised, :error, %Mix.Error{} = error, _stack}}),
    do: Exception.message(error)

  defp job_failure_reason(outcome), do: inspect(outcome, limit: 5)

  defp next_inspection(%{reuse_inspector?: false} = state), do: state
  defp next_inspection(%{failed?: true, fail_fast?: true} = state), do: state

  defp next_inspection(state) do
    case :queue.out(state.inspection_queue) do
      {{:value, {index, origin, request}}, queue} ->
        submit_inspection(%{state | inspection_queue: queue}, index, origin, request)

      {:empty, _queue} ->
        %{state | inspection_active?: false}
    end
  end

  defp submit_inspection(state, index, origin, request) do
    ref = make_ref()
    profile_job(state.context, state.items[index], :inspection, ref, origin)

    :ok =
      Scheduler.submit(state.scheduler, ref, %{
        id: "mix-inspection",
        resources: %{cpu: 1, memory_mib: 384},
        work: fn -> MixInspector.execute_request(request) end
      })

    %{
      state
      | inspection_active?: true,
        jobs: Map.put(state.jobs, ref, %{kind: :inspection, request: request})
    }
  end

  defp declared_reader?(entry, %{read_only?: true, preflight?: false}) do
    ImpactPolicy.standard_task(entry.command) in [nil, :compile, :test, :credo, :dialyzer, :docs]
  end

  defp declared_reader?(_entry, _config), do: false

  defp publish_inspections(state, records) do
    if not state.context.ordinary? and not (state.failed? and state.fail_fast?) do
      unless records == [] do
        profile_span(state.context, :inspection_publication, %{count: length(records)}, fn ->
          Enum.each(records, fn {slot, record} ->
            Store.put_inspection!(state.context.store, slot, record)
          end)
        end)
      end
    end

    state
  end

  defp publish_result(state, item, {result, post_state, reusable?, key, reason}) do
    metadata = item.metadata

    record =
      result_record(state.context.store, result, metadata, post_state, reusable?, key, reason)

    if not state.context.ordinary? and is_binary(record.command_hash) and
         metadata.decision.classification.kind != :opaque_writer do
      profile_span(state.context, :result_publication, profile_item(item), fn ->
        Store.record!(state.context.store, record)
      end)
    end

    metadata = Map.put(metadata, :record, record)

    outcome = %{
      status: if(Result.failed?(result), do: :failed, else: :executed),
      metadata: metadata
    }

    if metadata[:prerequisite?] == true and not Result.failed?(result) and
         not (state.failed? and state.fail_fast?) do
      state = %{state | results: [result | state.results]}

      put_item(state, %{
        item
        | phase: :waiting,
          prerequisite_done?: true,
          prerequisites: item.prerequisites ++ [outcome],
          scope: %{reads: :all, writes: :all}
      })
    else
      finish_occurrence(state, item, outcome, result)
    end
  end

  defp finish_occurrence(state, item, outcome, result) do
    outcome = Map.put(outcome, :prerequisites, item.prerequisites)
    state = put_item(state, %{item | phase: :done})

    state = %{
      state
      | outcomes: Map.put(state.outcomes, item.index, outcome),
        results: if(result, do: [result | state.results], else: state.results)
    }

    if result && Result.failed?(result) do
      if state.fail_fast? and not state.failed?, do: cancel_after_failure(state)

      %{state | failed?: true}
    else
      state
    end
  end

  defp cancel_after_failure(state) do
    Enum.each(state.jobs, fn {ref, job} ->
      if job.kind == :command,
        do: Scheduler.cancel_queued(state.scheduler, ref),
        else: Scheduler.cancel(state.scheduler, ref)
    end)
  end

  defp with_context(workspace, store, opts, internal_opts, fun, mode \\ :impact) do
    LocalLock.with_table(:blitz_impact_context, fn memo ->
      run_context(workspace, store, opts, internal_opts, fun, mode, memo)
    end)
  end

  defp run_context(workspace, store, opts, internal_opts, fun, mode, memo) do
    started = System.monotonic_time(:millisecond)
    provider = Keyword.get(internal_opts, :provider, Resources)
    ceilings = opts |> Keyword.get(:runner_opts, []) |> Keyword.get(:budget, [])

    capacity =
      if is_nil(store.owner) and mode != :ordinary do
        if is_atom(provider), do: provider.detect(ceilings), else: provider.detect.(ceilings)
      end

    context = %{
      workspace: workspace,
      ordinary?: mode == :ordinary,
      store: store,
      opts: opts,
      memo: memo,
      counters: memo,
      inherited_env: System.get_env(),
      inspection_available?: true,
      internal_opts: internal_opts,
      planning_capacity: capacity,
      git:
        if(store.owner || mode == :ordinary,
          do: %{},
          else: Git.metadata(workspace.root, counters: memo, store_dir: store.root)
        )
    }

    try do
      fun.(context)
    after
      emit_metrics(context, started)
    end
  end

  defp profile_item(item) do
    profile_phase(item, :command) |> Map.delete(:phase)
  end

  defp profile_phase(item, phase) do
    entry =
      if phase in [:command, :verify] and item[:metadata],
        do: item.metadata.entry,
        else: item.entry

    %{occurrence: item.index, project: entry.project, task: entry.task, phase: phase}
  end

  defp profile_job(context, item, phase, ref, origin \\ nil) do
    if context.internal_opts[:profile?] do
      fields = profile_phase(item, origin || phase)
      profile_event(context, :impact_job_submitted, Map.merge(fields, %{phase: phase, item: ref}))
    end
  end

  defp profile_event(context, event, fields) do
    if context.internal_opts[:profile?] do
      case context.internal_opts[:event_sink] do
        fun when is_function(fun, 2) -> fun.(event, fields)
        pid when is_pid(pid) -> send(pid, {:blitz_event, event, fields})
        _ -> :ok
      end
    end
  end

  defp profile_span(context, event, fields, fun) do
    if context.internal_opts[:profile?] do
      started = System.monotonic_time(:microsecond)

      try do
        fun.()
      after
        elapsed = System.monotonic_time(:microsecond) - started
        profile_event(context, event, Map.put(fields, :duration_us, elapsed))
      end
    else
      fun.()
    end
  end

  defp emit_metrics(context, started) do
    keys = [
      :file_opens,
      :file_bytes,
      :project_observations,
      :tree_visits,
      :git_subprocesses,
      :inspector_subprocesses,
      :inspector_cache_hits,
      :inspector_requests,
      :inspector_faults,
      :inspector_process_ms,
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

    fields = Map.put(counters, :elapsed_ms, System.monotonic_time(:millisecond) - started)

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

      conditional =
        if mode == :advisory and config.preflight? do
          entries
          |> Enum.filter(&match?({:missing, _}, prerequisites(&1.command, &1.state)))
          |> Enum.map(&initial_preflight(&1, context))
        else
          []
        end

      stages =
        if(conditional == [],
          do: [{task, entries}],
          else: [{:deps_get, conditional}, {task, entries}]
        )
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
      state: %{status: :unknown, dependency_roots: []},
      decision: nil,
      classification: nil
    }
  end

  defp initial_entry(entry, context) do
    state = initial_snapshot(entry, context)
    decision = decide(entry, state, context)
    Map.merge(entry, %{state: state, decision: decision, classification: decision.classification})
  end

  defp initial_preflight(dependent, context) do
    entry = acquisition_entry(dependent, dependent.state, context)
    state = initial_snapshot(entry, context)
    validate_preflight_scope!(dependent.state, entry.command, state)
    decision = acquisition_decision(entry, state, context)
    %{entry | state: state, decision: decision, classification: decision.classification}
  end

  defp acquisition_entry(dependent, state, context) do
    original = Acquisition.build!(context.workspace, dependent.command, state)
    command = mapped!(original, dependent.opts)
    %{dependent | task: :deps_get, original: original, command: command}
  end

  defp acquisition_decision(entry, state, context) do
    entry
    |> decide(state, context)
    |> preflight_decision()
    |> Map.merge(%{
      decision: :run,
      coverage_source: :prerequisite,
      reason: "dependency materialization is required"
    })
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

  defp conflict_scope(entry, state, classification, context) do
    roots = Map.get(state, :dependency_roots, [])

    roots =
      if state[:aggregate_docs_hash],
        do:
          Enum.map(
            MixWorkspace.project_paths(context.workspace),
            &Path.expand(&1, context.workspace.root)
          ) ++ roots,
        else: roots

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
      writer_scope(
        opaque_preparation?,
        classification,
        state,
        own,
        context.workspace.root,
        own_roots
      )

    %{reads: readers, writes: writes, prepare_read_only?: not opaque_preparation?}
  end

  defp writer_scope(true, _classification, _state, _own, _root, _roots), do: :all

  defp writer_scope(false, %{kind: kind} = classification, state, own, root, roots)
       when kind in [:writer, :acquisition] do
    if scoped_writer?(state, classification, own, root),
      do: Enum.map(roots, &{:root, &1}),
      else: :all
  end

  defp writer_scope(false, _classification, _state, _own, _root, _roots), do: []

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
    config = workspace.tasks[entry.task]
    tasks = if config && config.preflight?, do: [entry.task, :deps_get], else: [entry.task]

    opaque_mapper? =
      not is_nil(entry.opts[:command_mapper]) and is_nil(entry.opts[:command_mapper_cache_key])

    Enum.any?(tasks, &opaque_task?(workspace.tasks[&1], opaque_mapper?))
  end

  defp opaque_task?(%{read_only?: true}, _opaque_mapper?), do: false

  defp opaque_task?(_config, opaque_mapper?), do: opaque_mapper?

  defp prepare_task(entry, item, context) do
    config = MixWorkspace.task_config!(context.workspace, entry.task)
    proof? = proof_required?(entry, config, context)

    metadata? =
      proof? or config.preflight? or not is_nil(ImpactPolicy.standard_task(entry.command))

    state =
      if metadata? do
        ready_snapshot(entry, Map.put(context, :metadata_only?, not proof?))
      else
        %{status: :unknown, reason: :no_metadata_required, dependency_roots: []}
      end

    # This is one ready-boundary read of the same command and snapshot. The
    # decision must use the same materialization result as the preflight gate.
    materialization = if config.preflight?, do: decision_materialization(entry, state, context)

    if match?({:missing, _}, materialization) do
      if Map.get(item, :prerequisite_done?, false) do
        Mix.raise("dependency materialization remains missing after acquisition")
      end

      prepare_acquisition(entry, state, context, item)
    else
      decision = decide(entry, state, context, true, materialization)
      metadata = %{entry: entry, state: state, decision: decision, occurrence?: true}
      explain(decision, entry.opts)

      if decision.decision == :skip,
        do: {:skip, metadata},
        else: {:run, entry.command, metadata}
    end
  end

  defp proof_required?(entry, config, context) do
    custom_reader? =
      config.read_only? and
        (not is_nil(config.cache_key) or not is_nil(entry.opts[:command_mapper_cache_key]))

    not context.ordinary? and config.cache? and known_command_variant?(entry, config) and
      (not is_nil(ImpactPolicy.standard_task(entry.command)) or custom_reader?)
  end

  defp known_command_variant?(entry, config) do
    env_keyed? =
      not (is_function(config.env) or is_tuple(config.env)) or not is_nil(config.cache_key)

    mapper_keyed? =
      is_nil(entry.opts[:command_mapper]) or not is_nil(entry.opts[:command_mapper_cache_key])

    env_keyed? and mapper_keyed?
  end

  defp prepare_acquisition(dependent, state, context, item) do
    entry =
      Observation.immutable([memo: context.memo], {:ready_acquisition, item.index}, fn ->
        acquisition_entry(dependent, state, context)
      end)

    fetch_state = ready_snapshot(entry, Map.put(context, :metadata_only?, context.ordinary?))
    validate_preflight_scope!(state, entry.command, fetch_state)
    decision = acquisition_decision(entry, fetch_state, context)

    metadata = %{
      entry: entry,
      state: fetch_state,
      decision: decision,
      occurrence?: true,
      dependent: dependent,
      required_preflight?: true,
      prerequisite?: true
    }

    explain(decision, entry.opts)
    {:acquire, entry.command, metadata}
  end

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

  defp needs_verification?(result, metadata, context) do
    config = MixWorkspace.task_config!(context.workspace, metadata.entry.task)

    not Result.failed?(result) and
      (metadata[:required_preflight?] == true or
         metadata.decision.classification.kind == :acquisition or config.required_outputs != [] or
         (not context.ordinary? and metadata.decision.classification.reusable? and
            metadata.decision.known?))
  end

  defp verify_result(result, metadata, context) do
    config = MixWorkspace.task_config!(context.workspace, metadata.entry.task)

    context =
      context
      |> Map.put(:fresh_observation?, true)
      |> Map.put(:metadata_only?, not proof_required?(metadata.entry, config, context))

    post_state = fresh_snapshot(metadata.entry, context)
    post = decide(metadata.entry, post_state, context, false)
    result = verify_prerequisite(result, metadata, post_state, context)
    result = verify_outputs(result, post)
    {reusable?, key, reason} = reuse_outcome(result, metadata, post, post_state)
    {result, post_state, reusable? and not context.ordinary?, key, reason}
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
        after: Map.get(post_state, :status)
      }
    }
  end

  defp verify_prerequisite(%Result{failure_kind: nil} = result, metadata, post_state, context) do
    required? = Map.get(metadata, :required_preflight?, false)

    cond do
      required? ->
        dependent = metadata.dependent
        state = ready_snapshot(dependent, context)
        verify_materialization(result, prerequisites(dependent.command, state), true)

      metadata.decision.classification.kind == :acquisition ->
        verify_materialization(result, prerequisites(metadata.entry.command, post_state), false)

      true ->
        result
    end
  end

  defp verify_prerequisite(result, _metadata, _post_state, _context), do: result

  defp verify_materialization(result, {:missing, reasons}, _required?) do
    %{
      result
      | failure_kind: :startup_error,
        failure_reason:
          "dependency acquisition exited successfully but required artifacts are missing: #{inspect(reasons)}"
    }
  end

  defp verify_materialization(result, {:unknown, reason}, true) do
    %{
      result
      | failure_kind: :startup_error,
        failure_reason: "dependency acquisition could not be verified: #{inspect(reason)}"
    }
  end

  defp verify_materialization(result, {:unknown, _reason}, false), do: result
  defp verify_materialization(result, {:ok, :present}, _required?), do: result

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

  defp revoke_before_attempt!(metadata, context) do
    decision = metadata.decision
    scope = conflict_scope(metadata.entry, metadata.state, decision.classification, context)
    identity = expected_identity(decision)

    cond do
      scope.writes == :all ->
        Store.revoke_scope!(context.store, :all)
        Store.clear_inspections!(context.store)
        :ets.match_delete(context.memo, {{:mix_inspection, :_}, :_})
        :ets.match_delete(context.memo, {{:inspection_reply, :_}, :_, :_})

      scope.writes != [] ->
        Store.revoke_scope!(context.store, %{project_path: metadata.entry.project})

      not is_binary(decision.command_hash) ->
        Store.revoke_scope!(context.store, Map.take(identity, [:project_path, :task]))

      true ->
        :ok
    end

    if is_binary(decision.command_hash) and decision.classification.kind != :opaque_writer,
      do: Store.pending!(context.store, identity)

    :ok
  end

  defp decide(entry, state, context, coverage? \\ true, materialization \\ nil) do
    config = MixWorkspace.task_config!(context.workspace, entry.task)

    opts =
      Keyword.put(
        entry.opts,
        :declared_input_paths,
        invalidator_paths(context.workspace, entry.opts)
      )

    classification = ImpactPolicy.classify(entry.command, config, state, opts)

    base =
      if context.ordinary? do
        %{
          command: entry.command,
          task: entry.task,
          classification: classification,
          known?: false,
          input_state_hash: nil,
          task_state_hash: nil,
          command_hash: nil,
          env_hash: nil,
          project_task_hash: nil,
          workspace_state_hash: nil,
          materialization: materialization || decision_materialization(entry, state, context),
          outputs: required_outputs(entry.command, config.required_outputs),
          occurrence?: true
        }
      else
        decision_inputs(entry, state, classification, context, materialization)
      end

    decision_from_evidence(base, entry, state, context, coverage?)
  end

  defp decision_inputs(entry, state, classification, context, materialization) do
    project_hash = project_task_identity(state, classification.task)

    semantic = ImpactPolicy.semantic_workspace(context.workspace, entry.task, entry.opts)
    workspace_hash = Hash.hash("workspace", semantic)

    config = MixWorkspace.task_config!(context.workspace, entry.task)

    {command_hash, env_hash, executable_hash} =
      ImpactPolicy.command_identity(entry.command, state,
        memo: context.memo,
        observation_cache: context.memo,
        fresh_observation?: Map.get(context, :fresh_observation?, false),
        inherited_env: context.inherited_env,
        env_keys: context.workspace.env_keys ++ config.env_keys,
        explicit_env_keys: Enum.map(entry.original.env, &elem(&1, 0)),
        semantic_keys: {config.cache_key, entry.opts[:command_mapper_cache_key]},
        unknown_variant?: not known_command_variant?(entry, config)
      )

    git_known? =
      context.inspection_available? and
        explicit_git_known?(
          context.workspace.root,
          Keyword.put(entry.opts, :counters, context.counters)
        )

    known? =
      state.status == :ok and git_known? and is_binary(project_hash) and
        is_binary(workspace_hash) and is_binary(command_hash)

    materialization = materialization || decision_materialization(entry, state, context)

    task_hash =
      if known? do
        Hash.hash("task-state-config", %{
          workspace: workspace_hash,
          project: project_hash,
          command: command_hash,
          executable_content: executable_hash,
          task: entry.task,
          project_path: entry.project
        })
      end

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
      (entry.opts[:explain] == true or is_nil(context.store.owner) or
         Keyword.has_key?(entry.opts, :changed_files))
  end

  defp describe_decision(_base, true, _unknown, _covered, _impact, _evidence),
    do: {:force_run, "force requested", :force}

  defp describe_decision(
         %{classification: %{reusable?: false, reason: reason}},
         _force,
         _unknown,
         _covered,
         _impact,
         _evidence
       )
       when reason in [
              "task cache? is false",
              "task env callback requires cache_key",
              "command_mapper requires command_mapper_cache_key",
              "format may write tracked inputs"
            ],
       do: {:run, reason, :uncacheable}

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
        {:run, materialization_reason(base.materialization), :prerequisite}

      covered? ->
        {:skip, "exact passed task state exists", :exact_task_state}

      impacted? ->
        {:run, impact_reason, :impacted}

      true ->
        {:run, evidence_reason(evidence), :missing_evidence}
    end
  end

  defp materialization_reason({:missing, reasons}),
    do: "missing dependency materialization: #{inspect(reasons)}"

  defp materialization_reason({:unknown, reason}),
    do: "bootstrap uncertainty: #{inspect(reason)}"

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
  defp evidence_reason({:error, {:probe_read, :enoent}}), do: "missing exact passing evidence"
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

  defp static_command?(entry, config) do
    is_nil(entry.opts[:command_mapper]) and not is_function(config[:env]) and
      not is_tuple(config[:env])
  end

  defp refresh_command(entry, context) do
    original = MixWorkspace.command(context.workspace, entry.project, entry.task, entry.args)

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

    {:initial_snapshot, entry.project, inspection.command,
     Hash.hash(
       "selected-env",
       Environment.selected(entry.command, observation_opts(entry, context, []))
     ), inspection.args, invalidator_paths(context.workspace, entry.opts)}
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
          extra_config_inputs: extra_config_inputs(first.opts),
          memo: context.memo,
          observation_cache: context.memo,
          inherited_env: context.inherited_env,
          env_keys:
            context.workspace.env_keys ++
              MixWorkspace.task_config!(context.workspace, first.task).env_keys,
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
    opts = observation_opts(entry, context, extra_opts)
    fields = %{project: entry.project, task: entry.task, fresh?: opts[:fresh_observation?]}

    profile_span(context, :snapshot, fields, fn ->
      state = ProjectState.snapshot(context.workspace, entry.command, opts)
      if opts[:metadata_only?], do: state, else: add_aggregate_docs(state, entry, context, opts)
    end)
  end

  defp observation_opts(entry, context, extra_opts) do
    [
      store_dir: context.store.root,
      inspection_store: context.store,
      extra_config_inputs: extra_config_inputs(entry.opts),
      workspace_invalidators: invalidator_paths(context.workspace, entry.opts),
      memo: context.memo,
      observation_cache: context.memo,
      dispatch_inspection?: not Process.get(:blitz_inline_inspection?, false),
      inherited_env: context.inherited_env,
      fresh_observation?: Map.get(context, :fresh_observation?, false),
      metadata_only?: Map.get(context, :metadata_only?, false),
      env_keys:
        context.workspace.env_keys ++
          MixWorkspace.task_config!(context.workspace, entry.task).env_keys,
      explicit_env_keys: Enum.map(entry.original.env, &elem(&1, 0)),
      counters: context.counters,
      inspection_command: inspection_command(entry)
    ]
    |> Keyword.merge(extra_opts)
    |> Keyword.merge(advisory_inspection_opts(context))
  end

  # An internal advisory caller may supply the same observation boundary as
  # ProjectState.snapshot/3. Live evidence can only use the real inspector.
  defp advisory_inspection_opts(%{ordinary?: true}), do: []

  defp advisory_inspection_opts(%{store: %{owner: nil}, internal_opts: opts}),
    do:
      Keyword.merge(
        [cached_only?: true, dispatch_inspection?: false],
        Keyword.take(opts, [:inspector])
      )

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

      # Live aggregate preparation runs as one bounded local job.
      # Keep its aggregate walk serial instead of inventing a host observation.
      aggregate_opts =
        opts
        |> Keyword.put(:commands, commands)
        |> Keyword.put(:inspection_command, commands)
        |> Keyword.put(:serial_planning?, context.ordinary? or not is_nil(context.store.owner))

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

  defp decision_materialization(entry, state, context) do
    result = prerequisites(entry.command, state)

    if context.internal_opts[:profile?] do
      profile_event(context, :materialization_probe, %{
        project: entry.project,
        task: entry.task,
        fresh?: Map.get(context, :fresh_observation?, false),
        status: elem(result, 0)
      })
    end

    result
  end

  defp prerequisites(command, state) do
    if ImpactPolicy.standard_task(command) do
      Acquisition.materialization(command, state)
    else
      # Explicit keyed custom validation contracts own their prerequisites.
      if state.status == :ok, do: {:ok, :present}, else: {:unknown, state[:reason]}
    end
  end

  defp extra_config_inputs(opts),
    do: ImpactPolicy.policy!(Keyword.get(opts, :impact_policy, []))[:extra_config_inputs]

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
        |> Enum.flat_map(fn {_index, outcome} ->
          Map.get(outcome, :prerequisites, []) ++ [outcome]
        end)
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
