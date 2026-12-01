defmodule Blitz.Scheduler do
  @moduledoc false

  alias Blitz.{
    Admission,
    Command,
    ElasticCPU,
    MemoryWait,
    OutputBuffer,
    ProcessExecution,
    Resources,
    Result
  }

  # The invocation owns the registry so even an abruptly killed scheduler
  # can be settled before return. Dynamic work is supplied by its owner.
  def start(owner, opts, internal \\ []) when owner == self(),
    do: start(owner, opts, internal, nil)

  # Raw chains are known in full at entry. Settle them here rather than send
  # every completion to an owner that only decides which command comes next.
  # Dynamic workspace jobs still require owner acknowledgement/publication.
  def run_commands(items, opts, internal) do
    {ready, waiting} = Enum.split_with(items, &is_nil(&1.predecessor))

    plan = %{
      ready: Enum.reverse(Enum.map(ready, &static_job/1)),
      successors: Map.new(waiting, &{&1.predecessor, static_job(&1)}),
      results: %{},
      stopped?: false
    }

    scheduler = start(self(), opts, internal, plan)

    try do
      receive do
        {:command_results, pid, results} when pid == scheduler.pid ->
          results

        {:DOWN, monitor, :process, pid, reason} = message
        when monitor == scheduler.monitor and pid == scheduler.pid ->
          send(self(), message)
          exit({:scheduler_crash, reason})
      end
    after
      close(scheduler)
    end
  end

  defp static_job(item), do: command_job(item.index, item.command, item.stage)

  defp start(owner, opts, internal, plan) do
    options = validate_options!(opts) |> Map.new()

    internal =
      Keyword.validate!(internal,
        provider: Resources,
        clock: fn -> System.monotonic_time(:millisecond) end,
        event_sink: nil,
        profile?: false,
        memory_policy: :dynamic,
        executor: &ProcessExecution.run/2
      )
      |> Map.new()

    unless internal.memory_policy in [:dynamic, :strict],
      do: raise(ArgumentError, "invalid memory policy")

    options = Map.put(options, :group, execution_group!(options, internal))
    budget = provider_call(internal.provider, :detect, [options.budget])
    registry = :ets.new(:blitz_worker_registry, [:bag, :public])

    {pid, monitor} =
      spawn_monitor(fn ->
        owner_ref = Process.monitor(owner)

        receive do
          :start -> schedule(owner, owner_ref, budget, options, internal, registry, plan)
          {:DOWN, ^owner_ref, :process, ^owner, _reason} -> :ok
        end
      end)

    # Retain cleanup ownership whichever of the invocation owner or scheduler
    # dies first. No work can be submitted before the heir is installed.
    :ets.setopts(registry, {:heir, pid, :cleanup})
    send(pid, :start)
    %{pid: pid, monitor: monitor, registry: registry, owner: owner}
  end

  def submit(scheduler, ref, spec), do: submit_many(scheduler, [{ref, spec}])

  def submit_many(scheduler, specs) do
    jobs = Enum.map(specs, fn {ref, spec} -> normalize_job(ref, spec) end)
    request(scheduler, {:submit, jobs})
  end

  def cancel(scheduler, ref), do: request(scheduler, {:cancel_job, ref})
  def fail_fast(scheduler), do: request(scheduler, :fail_fast)

  def acknowledge(scheduler, ref) when scheduler.owner == self(),
    do: send(scheduler.pid, {:acknowledge, self(), ref})

  def close(scheduler) when scheduler.owner == self() do
    if Process.alive?(scheduler.pid), do: send(scheduler.pid, {:close, self()})

    receive do
      {:DOWN, ref, :process, pid, _reason}
      when ref == scheduler.monitor and pid == scheduler.pid ->
        :ok
    end

    cancel_registered_workers(scheduler.registry)
    :ets.delete(scheduler.registry)
    flush(scheduler.pid)
  end

  defp flush(pid) do
    receive do
      {:completed, ^pid, _ref, _outcome} -> flush(pid)
    after
      0 -> :ok
    end
  end

  defp request(scheduler, operation) do
    unless scheduler.owner == self(),
      do: raise(ArgumentError, "only the scheduler owner may submit or cancel")

    token = make_ref()
    send(scheduler.pid, {:request, self(), token, operation})

    receive do
      {^token, response} ->
        response

      {:DOWN, ref, :process, pid, reason} = message
      when ref == scheduler.monitor and pid == scheduler.pid ->
        send(self(), message)
        exit({:scheduler_crash, reason})
    end
  end

  defp normalize_job(ref, %{command: command} = spec),
    do: command_job(ref, Command.new(command), spec[:stage])

  defp normalize_job(ref, %{work: work, resources: demand} = spec) when is_function(work, 0) do
    %{
      index: ref,
      command: nil,
      work: work,
      kind: :local,
      resources: Command.demand!("local", demand),
      id: spec[:id] || "local",
      stage: spec[:stage]
    }
  end

  defp command_job(ref, command, stage) do
    %{
      index: ref,
      command: command,
      work: nil,
      kind: :command,
      resources: command.resources,
      id: command.id,
      stage: stage
    }
  end

  @doc false
  def validate_options!(opts) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "runner options must be a keyword list")

    opts =
      Keyword.validate!(opts,
        budget: [],
        timeout: :infinity,
        fail_fast?: false,
        announce?: true,
        emit_output?: true,
        prefix_output?: true,
        memory_wait_timeout: 15_000,
        diagnostics: :off,
        elastic_cpu?: false
      )

    Resources.validate_ceilings!(opts[:budget])
    timeout = opts[:timeout]

    unless timeout == :infinity or (is_integer(timeout) and timeout > 0),
      do: raise(ArgumentError, "timeout must be a positive integer or :infinity")

    Enum.each([:fail_fast?, :announce?, :emit_output?, :prefix_output?, :elastic_cpu?], fn key ->
      unless is_boolean(opts[key]), do: raise(ArgumentError, "#{key} must be boolean")
    end)

    unless is_integer(opts[:memory_wait_timeout]) and opts[:memory_wait_timeout] >= 0,
      do: raise(ArgumentError, "memory_wait_timeout must be a non-negative integer")

    unless opts[:diagnostics] in [:off, :summary, :trace],
      do: raise(ArgumentError, "diagnostics must be :off, :summary or :trace")

    opts
  end

  defp execution_group!(options, internal) do
    if internal.executor == (&ProcessExecution.run/2) do
      group = ProcessExecution.group_tools()

      if options.timeout != :infinity and is_nil(group) do
        raise ArgumentError, "finite timeout requires GNU timeout and kill (gtimeout on macOS)"
      end

      group
    end
  end

  defp schedule(owner, monitor, budget, options, internal, registry, plan) do
    Process.flag(:trap_exit, true)
    store = :ets.new(__MODULE__, [:set, :public])
    started = internal.clock.()
    memory = Admission.new(budget, internal.memory_policy)

    memory =
      if budget.initial_sample,
        do: Admission.observe(memory, budget.initial_sample, 0, 0),
        else: memory

    state = %{
      pending: [],
      static: plan,
      registry: registry,
      running: %{},
      cleanup_replies: %{},
      accepted: MapSet.new(),
      awaiting: MapSet.new(),
      closing?: false,
      order: 0,
      completed: 0,
      actual_commands: 0,
      weight: 0,
      reserved: 0,
      ready_at: %{},
      block_events: %{},
      budget: budget,
      memory: memory,
      memory_wait: MemoryWait.new(options.memory_wait_timeout),
      elastic: ElasticCPU.new(),
      elastic_needed?: false,
      memory_blocked?: false,
      options: options,
      internal: internal,
      tail_store: store,
      owner: owner,
      monitor: monitor,
      started: started,
      heartbeat_at: started + 10_000,
      sample_cache: budget.initial_sample,
      memory_sample_ref: nil,
      sample_ready?: false,
      last_psi_at: nil,
      stats: %{
        admitted: 0,
        skipped: 0,
        degraded: 0,
        recovered: 0,
        elastic: 0,
        max_weight: 0,
        max_reserved: 0,
        memory_probes: 0,
        memory_probe_ms: 0,
        pressure_probes: 0,
        pressure_probe_ms: 0,
        output_chunks: 0,
        output_bytes: 0,
        output_lines: 0,
        output_emit_us: 0,
        output_io_us: 0,
        reasons: %{}
      }
    }

    try do
      state =
        event(state, :run_started, %{
          nominal_mcpu: budget.cpu_millicpus,
          detected_mcpu: budget.detected_cpu_millicpus,
          explicit_cpu_mcpu: budget.explicit_cpu_millicpus,
          explicit_memory_mib: budget.explicit_memory_mib,
          physical_memory_mib: budget.physical_memory_mib,
          usable_physical_memory_mib: budget.usable_physical_memory_mib,
          scope: budget.initial_sample[:scope],
          sources: Map.get(budget, :cpu_sources),
          headroom_status: budget.initial_sample[:status],
          scheduler: self()
        })

      if options.announce?, do: IO.puts("Blitz: #{budget.cpu_millicpus} mCPU; admission=advisory")
      state = loop(state)

      event(
        state,
        :run_finished,
        Map.merge(state.stats, %{
          elapsed_ms: now(state) - state.started,
          actual_count: state.actual_commands,
          job_count: state.completed,
          memory_wait_ms: MemoryWait.charge(state.memory_wait, now(state)).used
        })
      )

      if state.static && not state.closing?,
        do: send(owner, {:command_results, self(), state.static.results})
    after
      cancel_registered_workers(registry)
      Process.demonitor(monitor, [:flush])
      :ets.delete(store)
    end
  end

  defp loop(state) do
    state = state |> poll() |> advance_static() |> heartbeat()

    state =
      if not state.closing? and MapSet.size(state.awaiting) == 0,
        do: admission_pass(state),
        else: %{state | memory_blocked?: false, elastic_needed?: false}

    cond do
      # An admission failure may settle a chain without a worker message.
      # Process that transition before admitting again or waiting.
      state.static && MapSet.size(state.awaiting) > 0 -> loop(state)
      finished?(state) -> state
      true -> state |> await() |> loop()
    end
  end

  defp finished?(state) do
    map_size(state.running) == 0 and
      (state.closing? or (not is_nil(state.static) and state.pending == []))
  end

  # Apply successor admission only between queue passes. A feasibility failure
  # in the middle of a pass must not overwrite newly queued work or cancellation.
  defp advance_static(%{static: nil} = state), do: state
  defp advance_static(%{closing?: true} = state), do: %{state | awaiting: MapSet.new()}

  defp advance_static(state) do
    jobs = Enum.reverse(state.static.ready)
    state = put_in(state.static.ready, [])
    state = if state.static.stopped?, do: cancel_pending(state), else: enqueue_jobs(state, jobs)
    %{state | awaiting: MapSet.new()}
  end

  defp admission_pass(state) do
    state = %{state | memory_blocked?: false, elastic_needed?: false}
    state = if needs_memory_sample?(state), do: sample_memory(state), else: state

    if state.memory_sample_ref do
      state
    else
      state = state |> admit_jobs() |> maybe_elastic() |> expire_memory_wait()

      wait =
        MemoryWait.update(
          state.memory_wait,
          now(state),
          state.memory_blocked?,
          map_size(state.running)
        )

      %{state | memory_wait: %{wait | since: nil}}
    end
  end

  defp needs_memory_sample?(state) do
    free = Admission.free_cpu(state.budget.cpu_millicpus, state.weight)

    Enum.any?(state.pending, fn item ->
      cpu = Admission.effective_cpu(item.resources.cpu, state.budget.cpu_millicpus)
      cpu <= free or elastic_memory_candidate?(state, cpu)
    end)
  end

  defp elastic_memory_candidate?(state, cpu),
    do: elastic_enabled?(state) and in_elastic_envelope?(state, cpu)

  defp elastic_enabled?(state),
    do: state.options.elastic_cpu? and is_nil(state.budget.explicit_cpu_millicpus)

  defp in_elastic_envelope?(state, cpu),
    do: state.weight + cpu <= ElasticCPU.envelope(state.budget.cpu_millicpus)

  defp sample_memory(%{sample_ready?: true} = state), do: %{state | sample_ready?: false}
  defp sample_memory(%{memory_sample_ref: ref} = state) when not is_nil(ref), do: state

  defp sample_memory(state) do
    time = now(state)
    cached = state.sample_cache

    pressure? =
      state.memory_wait.next_at != nil and
        (is_nil(state.last_psi_at) or time - state.last_psi_at >= 1000)

    started = now(state)

    cond do
      reusable_sample?(state, cached, time) ->
        state

      state.budget.platform == {:unix, :darwin} ->
        start_memory_sample(state, pressure?, time)

      true ->
        probe_started = if state.internal.profile?, do: System.monotonic_time(:microsecond)

        sample =
          provider_call(state.internal.provider, :sample, [state.budget, [pressure?: pressure?]])

        state =
          if state.internal.profile? do
            profile_event(state, :synchronous_memory_sample, %{
              duration_us: System.monotonic_time(:microsecond) - probe_started
            })
          else
            state
          end

        apply_memory_sample(state, sample, max(0, now(state) - started), true, pressure?, time)
    end
  end

  defp reusable_sample?(state, cached, time) do
    ttl = if state.budget.platform == {:unix, :darwin}, do: 250, else: 100

    # The discovery observation is already applied before the first admission.
    # A drained active set or retry invalidates the cache, so a still-current
    # observation can be used directly without reapplying or resetting debits.
    match?(%{status: :ok, observed_at: at} when is_integer(at), cached) and
      time >= cached.observed_at and time - cached.observed_at <= ttl and
      is_nil(state.memory_wait.next_at)
  end

  defp start_memory_sample(state, pressure?, time) do
    provider = state.internal.provider
    budget = state.budget

    task =
      start_worker(state.registry, fn ->
        provider_call(provider, :sample, [budget, [pressure?: pressure?]])
      end)

    job = %{
      kind: :resource_sample,
      cpu: 0,
      memory: 0,
      started: time,
      pid: task.pid,
      pressure?: pressure?
    }

    %{
      state
      | running: Map.put(state.running, task.ref, job),
        memory_sample_ref: task.ref,
        memory_wait: %{state.memory_wait | since: nil, next_at: nil}
    }
  end

  defp apply_memory_sample(state, sample, elapsed, probed?, pressure?, time) do
    {state, sample} = rediscover_scope(state, sample)

    memory =
      Admission.observe(state.memory, sample, total_reserved(state), active_reservations(state))

    old = state.memory

    state = %{
      state
      | memory: memory,
        sample_cache: sample,
        last_psi_at: if(pressure?, do: time, else: state.last_psi_at)
    }

    state =
      if probed?,
        do: update_stats(state, %{memory_probes: 1, memory_probe_ms: elapsed}),
        else: state

    state =
      if old.headroom != memory.headroom,
        do: event(state, :headroom_changed, memory_fields(state)),
        else: state

    report_memory_transition(state, old.degraded?, Map.get(sample, :reason), time)
  end

  defp report_memory_transition(%{memory: %{degraded?: true}} = state, false, reason, _time) do
    state |> update_stats(%{degraded: 1}) |> event(:degraded, %{reason: reason})
  end

  defp report_memory_transition(%{memory: %{degraded?: false}} = state, true, _reason, time) do
    state
    |> update_stats(%{recovered: 1})
    |> event(:recovered, memory_fields(state))
    |> Map.put(:memory_wait, MemoryWait.recovered(state.memory_wait, time))
  end

  defp report_memory_transition(state, _previous, _reason, _time), do: state

  defp rediscover_scope(state, %{reason: :resource_scope_changed}) do
    budget = provider_call(state.internal.provider, :detect, [state.options.budget])

    sample =
      budget.initial_sample || provider_call(state.internal.provider, :sample, [budget, []])

    {%{state | budget: budget, elastic: ElasticCPU.new()}, sample}
  end

  defp rediscover_scope(state, %{status: :ok} = sample) do
    budget =
      Enum.reduce([:physical_memory_mib, :usable_physical_memory_mib], state.budget, fn key,
                                                                                        acc ->
        if Map.has_key?(sample, key), do: Map.put(acc, key, sample[key]), else: acc
      end)

    {%{state | budget: budget}, sample}
  end

  defp rediscover_scope(state, sample), do: {state, sample}

  # Walk the priority-ordered queue once. Keep non-admitted entries in
  # order, without filtering the entire queue for each successful launch.
  defp admit_jobs(state), do: admit_jobs(state, state.pending, [], length(state.pending))

  defp admit_jobs(state, [], kept, _count), do: %{state | pending: Enum.reverse(kept)}

  defp admit_jobs(state, [item | rest], kept, count) do
    demand = item.resources.memory_mib
    cpu = Admission.effective_cpu(item.resources.cpu, state.budget.cpu_millicpus)
    cpu_ok? = cpu <= Admission.free_cpu(state.budget.cpu_millicpus, state.weight)

    case Admission.feasibility(demand, state.budget, state.memory) do
      {:error, reason, message} ->
        state = admission_failure(state, item, reason, message)
        %{state | pending: Enum.reverse(kept, rest)}

      :ok ->
        admit_feasible(state, item, rest, kept, count, cpu, cpu_ok?)
    end
  end

  defp admit_feasible(state, item, rest, kept, count, cpu, true) do
    if fits_memory?(state, item.resources.memory_mib) do
      state |> launch_job(item, cpu, :nominal) |> admit_jobs(rest, kept, count - 1)
    else
      state = block(state, item, memory_reason(state), count)
      admit_jobs(%{state | memory_blocked?: true}, rest, [item | kept], count)
    end
  end

  defp admit_feasible(state, item, rest, kept, count, _cpu, false) do
    state |> block(item, :cpu, count) |> admit_jobs(rest, [item | kept], count)
  end

  defp fits_memory?(state, demand),
    do:
      Admission.fits?(
        demand,
        state.memory,
        state.budget,
        state.reserved,
        active_reservations(state)
      )

  defp total_reserved(state), do: state.reserved

  defp active_reservations(state),
    do: map_size(state.running) - if(state.memory_sample_ref, do: 1, else: 0)

  defp launch_job(state, item, cpu, mode) do
    options =
      state.options
      |> Map.put(:tail_store, state.tail_store)
      |> Map.put(:tail_store_key, item.index)

    executor = state.internal.executor

    task =
      start_worker(state.registry, fn ->
        if item.kind == :command, do: executor.(item.command, options), else: item.work.()
      end)

    queue_wait = queue_wait(state, item)

    job = %{
      kind: item.kind,
      item: item,
      cpu: cpu,
      memory: item.resources.memory_mib,
      started: now(state),
      pid: task.pid,
      queue_wait_ms: queue_wait
    }

    state = reserve(state, task.ref, job)
    state = update_stats(state, %{admitted: 1, elastic: if(mode == :elastic, do: 1, else: 0)})

    event(state, :admitted, %{
      item: item.index,
      stage: item.stage,
      id: item.id,
      kind: item.kind,
      mode: mode,
      cpu_millicpus: cpu,
      memory_mib: job.memory,
      queue_wait_ms: queue_wait,
      weight: state.weight,
      reserved: state.reserved,
      memory_mode: memory_mode(state)
    })
  end

  defp queue_wait(state, item),
    do: max(0, now(state) - Map.get(state.ready_at, item.index, now(state)))

  defp reserve(state, ref, job) do
    state = %{
      state
      | running: Map.put(state.running, ref, job),
        weight: state.weight + job.cpu,
        reserved: state.reserved + job.memory,
        memory: Admission.debit(state.memory, job.memory),
        elastic: ElasticCPU.launched(state.elastic, now(state)),
        memory_wait: MemoryWait.recovered(state.memory_wait, now(state))
    }

    stats = %{
      state.stats
      | max_weight: max(state.stats.max_weight, state.weight),
        max_reserved: max(state.stats.max_reserved, total_reserved(state))
    }

    %{state | stats: stats}
  end

  defp live_headroom?(state), do: is_integer(state.memory.headroom) and not state.memory.degraded?

  defp maybe_elastic(state) do
    allowed? =
      MapSet.size(state.awaiting) == 0 and elastic_enabled?(state) and
        state.budget.platform == {:unix, :linux} and
        map_size(state.running) > 0 and live_headroom?(state)

    case allowed? && elastic_candidate(state) do
      {item, cpu} -> admit_elastic(state, item, cpu)
      _none -> %{state | elastic: ElasticCPU.suspend(state.elastic)}
    end
  end

  defp admit_elastic(state, item, cpu) do
    state = %{state | elastic_needed?: true}
    state = if ElasticCPU.due?(state.elastic, now(state)), do: sample_elastic(state), else: state

    if ElasticCPU.eligible?(
         state.elastic,
         state.budget,
         state.weight,
         cpu,
         now(state),
         true,
         state.memory.adverse?,
         command_count(state)
       ) do
      state |> remove_pending(item) |> launch_job(item, cpu, :elastic)
    else
      state
    end
  end

  defp elastic_candidate(state) do
    Enum.find_value(state.pending, fn item ->
      cpu = Admission.effective_cpu(item.resources.cpu, state.budget.cpu_millicpus)

      if item.kind == :command and
           cpu > Admission.free_cpu(state.budget.cpu_millicpus, state.weight) and
           in_elastic_envelope?(state, cpu) and fits_memory?(state, item.resources.memory_mib),
         do: {item, cpu}
    end)
  end

  defp sample_elastic(state) do
    started = now(state)
    sample = provider_call(state.internal.provider, :elastic_sample, [state.budget])
    sample = if is_map(sample), do: sample, else: %{status: :unknown, reason: :malformed}
    elastic = ElasticCPU.observe(state.elastic, sample, now(state))
    memory = Admission.observe_pressure(state.memory, Map.get(sample, :memory_pressure))
    old_policy = Admission.strict?(state.memory)

    state = %{
      state
      | elastic: elastic,
        memory: memory,
        last_psi_at:
          if(Map.get(sample, :status) == :ok and is_integer(sample[:observed_at]),
            do: sample.observed_at,
            else: state.last_psi_at
          )
    }

    state =
      if old_policy != Admission.strict?(memory),
        do: event(state, :headroom_changed, memory_fields(state)),
        else: state

    state =
      update_stats(state, %{pressure_probes: 1, pressure_probe_ms: max(0, now(state) - started)})

    event(state, :elastic_confirmation, %{
      confirmations: elastic.confirmations,
      valid?: elastic.reason in [:baseline, :healthy, :pressure_or_busy],
      reason: elastic.reason,
      utilization: elastic.utilization
    })
  end

  defp expire_memory_wait(state) do
    if state.memory_blocked? and map_size(state.running) == 0 and
         MapSet.size(state.awaiting) == 0 and
         MemoryWait.exhausted?(state.memory_wait, now(state)) do
      expire_memory_job(
        state,
        Enum.find(state.pending, &(not fits_memory?(state, &1.resources.memory_mib)))
      )
    else
      state
    end
  end

  defp expire_memory_job(state, nil), do: state

  defp expire_memory_job(state, item) do
    reason =
      if state.memory.degraded?, do: :memory_telemetry_timeout, else: :memory_headroom_timeout

    admission_failure(
      remove_pending(state, item),
      item,
      reason,
      "#{reason}: shared memory wait allowance (#{state.options.memory_wait_timeout}ms) exhausted"
    )
  end

  defp admission_failure(state, item, reason, message) do
    outcome =
      if item.kind == :command do
        result = Result.admission_error(item.command, reason, message, queue_wait(state, item))
        ProcessExecution.announce_completion(result, state.options)
        {:ok, result}
      else
        {:error, {reason, message}}
      end

    deliver(state, item, outcome)
  end

  defp remove_pending(state, item),
    do: %{state | pending: Enum.reject(state.pending, &(&1.index == item.index))}

  defp deliver(state, item, outcome) do
    state = notify_completion(state, item, outcome)

    state = %{
      state
      | awaiting: MapSet.put(state.awaiting, item.index),
        completed: state.completed + 1,
        ready_at: Map.delete(state.ready_at, item.index),
        block_events: Map.delete(state.block_events, item.index),
        actual_commands:
          state.actual_commands + if(match?({:ok, %Result{}}, outcome), do: 1, else: 0)
    }

    case outcome do
      {:ok, %Result{} = result} ->
        event(state, :completed, %{
          item: item.index,
          stage: item.stage,
          id: result.id,
          duration_ms: result.duration_ms,
          queue_wait_ms: result.queue_wait_ms,
          failure_kind: result.failure_kind,
          admission_reason: result.admission_reason
        })

      _ ->
        event(state, :completed, %{item: item.index, id: item.id, kind: item.kind})
    end
  end

  defp notify_completion(%{static: nil} = state, item, outcome) do
    send(state.owner, {:completed, self(), item.index, outcome})
    state
  end

  defp notify_completion(state, item, {:ok, %Result{} = result}) do
    {next, successors} = Map.pop(state.static.successors, item.index)

    plan = %{
      state.static
      | successors: successors,
        results: Map.put(state.static.results, item.index, result)
    }

    %{state | static: settle_chain(plan, next, result, state.options.fail_fast?, state.closing?)}
  end

  defp notify_completion(state, _item, :canceled), do: state

  defp settle_chain(plan, _next, _result, _fail_fast?, true), do: plan
  defp settle_chain(%{stopped?: true} = plan, _next, _result, _fail_fast?, _closing?), do: plan

  defp settle_chain(plan, next, result, fail_fast?, _closing?) do
    cond do
      Result.failed?(result) and fail_fast? ->
        %{plan | stopped?: true, successors: %{}, ready: []}

      Result.failed?(result) or is_nil(next) ->
        plan

      true ->
        %{plan | ready: [next | plan.ready]}
    end
  end

  defp complete_worker(state, ref, reply) do
    job = Map.fetch!(state.running, ref)
    reply = if job[:canceled?], do: :canceled, else: reply

    # Normal port execution already joined its guardian. Only still-live
    # guardians require monitoring, and their reservation stays charged until
    # the last cleanup finishes. The registry is keyed by the worker, not a
    # global collection of unrelated active guards.
    count = monitor_cleanup(state.registry, ref, job.pid)

    if count == 0 do
      finish_worker(state, ref, reply)
    else
      state = profile_worker(state, :worker_cleanup_wait, job)
      %{state | cleanup_replies: Map.put(state.cleanup_replies, ref, {reply, count})}
    end
  end

  defp monitor_cleanup(registry, ref, pid) do
    monitors =
      for {_, guard, :guard} <- :ets.lookup(registry, {:guard, pid}),
          Process.alive?(guard),
          do: :erlang.monitor(:process, guard, [{:tag, {:blitz_cleanup, ref}}])

    length(monitors)
  end

  defp finish_worker(state, ref, reply) do
    {job, running} = Map.pop!(state.running, ref)
    :ets.delete(state.registry, ref)
    :ets.delete(state.registry, {:guard, job.pid})

    state = %{
      state
      | running: running,
        weight: state.weight - job.cpu,
        reserved: state.reserved - job.memory,
        cleanup_replies: Map.delete(state.cleanup_replies, ref),
        sample_cache: if(map_size(running) == 0, do: nil, else: state.sample_cache)
    }

    state = profile_worker(state, :worker_released, job)
    handle_worker_reply(state, job, reply)
  end

  defp handle_worker_reply(state, %{kind: :resource_sample} = job, reply),
    do: finish_resource_sample(state, job, reply)

  defp handle_worker_reply(state, %{kind: :local} = job, reply) do
    outcome =
      case reply do
        {:ok, value} -> {:ok, value}
        :canceled -> :canceled
        other -> {:error, other}
      end

    deliver(state, job.item, outcome)
  end

  defp handle_worker_reply(state, job, reply) do
    complete? = match?({:ok, %Result{}}, reply)

    state =
      output_metrics(
        state,
        job.item.index,
        OutputBuffer.metrics_from_store(state.tail_store, job.item.index),
        complete?
      )

    outcome =
      case reply do
        {:ok, %Result{} = result} ->
          {:ok, %{result | queue_wait_ms: job.queue_wait_ms}}

        :canceled ->
          :canceled

        other ->
          tail = OutputBuffer.tail_from_store(state.tail_store, job.item.index)

          result =
            Result.worker_crash(
              job.item.command,
              max(0, now(state) - job.started),
              tail,
              inspect(other, limit: 10)
            )

          result = %{result | queue_wait_ms: job.queue_wait_ms}
          ProcessExecution.announce_completion(result, state.options)
          {:ok, result}
      end

    OutputBuffer.clear_store(state.tail_store, job.item.index)
    deliver(state, job.item, outcome)
  end

  defp finish_resource_sample(state, job, outcome) do
    sample =
      case outcome do
        {:ok, value} -> value
        _failure -> %{status: :unknown, reason: :resource_probe_failed, required?: true}
      end

    %{state | memory_sample_ref: nil, sample_ready?: true}
    |> apply_memory_sample(
      sample,
      max(0, now(state) - job.started),
      true,
      job.pressure?,
      job.started
    )
  end

  defp start_worker(registry, fun) do
    context = %{coordinator: self(), registry: registry}
    token = make_ref()

    task =
      Task.async(fn ->
        receive do
          ^token -> run_worker(context, fun)
        end
      end)

    :ets.insert(registry, {task.ref, task.pid, :worker})
    send(task.pid, token)
    task
  end

  defp run_worker(context, fun) do
    Process.put({ProcessExecution, :cleanup_context}, context)

    try do
      {:ok, fun.()}
    catch
      kind, reason -> {:raised, kind, reason, __STACKTRACE__}
    end
  end

  # The registry survives either owner. Stop workers first, so they cannot
  # register any new guardians, then join every outstanding resource owner.
  defp cancel_registered_workers(registry) do
    monitors =
      for {_ref, pid, :worker} <- :ets.match_object(registry, {:_, :_, :worker}) do
        ref = Process.monitor(pid)
        Process.unlink(pid)
        Process.exit(pid, :kill)
        {ref, pid}
      end

    wait_monitors(monitors)
    wait_guards(registry)
  end

  defp wait_monitors(monitors) do
    Enum.each(monitors, fn {ref, pid} ->
      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      end
    end)
  end

  defp wait_guards(registry) do
    monitors =
      for {_key, pid, :guard} <- :ets.match_object(registry, {:_, :_, :guard}),
          Process.alive?(pid),
          do: {Process.monitor(pid), pid}

    wait_monitors(monitors)
  end

  defp poll(state) do
    receive do
      message -> state |> handle_message(message) |> poll()
    after
      0 -> state
    end
  end

  defp handle_message(state, {:request, owner, token, {:submit, jobs}})
       when owner == state.owner do
    refs = Enum.map(jobs, & &1.index)

    if state.closing? or refs != Enum.uniq(refs) or
         Enum.any?(refs, &MapSet.member?(state.accepted, &1)) do
      send(owner, {token, {:error, :duplicate_or_closed}})
      state
    else
      send(owner, {token, :ok})
      enqueue_jobs(state, jobs)
    end
  end

  defp handle_message(state, {:request, owner, token, {:cancel_job, ref}})
       when owner == state.owner do
    state = cancel_job(state, ref)
    send(owner, {token, :ok})
    state
  end

  defp handle_message(state, {:request, owner, token, :fail_fast}) when owner == state.owner do
    state = cancel_pending(state)

    state =
      Enum.reduce(state.running, state, fn {ref, job}, acc ->
        if job.kind == :local, do: cancel_active(acc, ref, job), else: acc
      end)

    send(owner, {token, :ok})
    state
  end

  defp handle_message(state, {:acknowledge, owner, ref}) when owner == state.owner,
    do: %{state | awaiting: MapSet.delete(state.awaiting, ref)}

  defp handle_message(state, {:close, owner}) when owner == state.owner, do: close_jobs(state)

  defp handle_message(state, {:DOWN, ref, :process, _pid, _reason}) when ref == state.monitor,
    do: close_jobs(state)

  defp handle_message(state, {ref, reply}) when is_map_key(state.running, ref) do
    Process.demonitor(ref, [:flush])
    complete_worker(state, ref, reply)
  end

  defp handle_message(state, {:DOWN, ref, :process, _pid, reason})
       when is_map_key(state.running, ref) do
    complete_worker(state, ref, {:crash, reason})
  end

  defp handle_message(state, {{:blitz_cleanup, ref}, _monitor, :process, _pid, _reason}) do
    case state.cleanup_replies[ref] do
      {reply, 1} ->
        finish_worker(state, ref, reply)

      {reply, count} ->
        %{state | cleanup_replies: Map.put(state.cleanup_replies, ref, {reply, count - 1})}

      nil ->
        state
    end
  end

  defp handle_message(state, :blitz_tick), do: retry_due(state)
  defp handle_message(state, _message), do: state

  defp enqueue_jobs(state, []), do: state

  defp enqueue_jobs(state, jobs) do
    {jobs, order} =
      Enum.map_reduce(jobs, state.order, fn item, order ->
        {Map.put(item, :order, order), order + 1}
      end)

    refs = Enum.map(jobs, & &1.index)
    pending = Enum.sort_by(state.pending ++ jobs, &{-&1.resources.priority, &1.order})
    ready_at = Enum.reduce(refs, state.ready_at, &Map.put(&2, &1, now(state)))

    %{
      state
      | pending: pending,
        order: order,
        ready_at: ready_at,
        accepted: MapSet.union(state.accepted, MapSet.new(refs))
    }
  end

  defp cancel_job(state, ref) do
    case Enum.find(state.pending, &(&1.index == ref)) do
      nil ->
        cancel_running_job(state, ref)

      item ->
        state |> remove_pending(item) |> deliver(item, :canceled)
    end
  end

  defp cancel_running_job(state, ref) do
    case Enum.find(state.running, fn {_monitor, job} ->
           job.kind != :resource_sample and job.item.index == ref
         end) do
      nil -> state
      {monitor, job} -> cancel_active(state, monitor, job)
    end
  end

  defp cancel_active(state, monitor, job) do
    Process.unlink(job.pid)
    Process.exit(job.pid, :kill)

    replies =
      case state.cleanup_replies[monitor] do
        {_reply, count} -> Map.put(state.cleanup_replies, monitor, {:canceled, count})
        nil -> state.cleanup_replies
      end

    %{
      state
      | running: Map.put(state.running, monitor, Map.put(job, :canceled?, true)),
        cleanup_replies: replies
    }
  end

  defp cancel_pending(state) do
    Enum.reduce(state.pending, %{state | pending: []}, fn item, acc ->
      deliver(acc, item, :canceled)
    end)
  end

  defp close_jobs(state) do
    state = cancel_pending(%{state | closing?: true})
    Enum.reduce(state.running, state, fn {ref, job}, acc -> cancel_active(acc, ref, job) end)
  end

  defp await(state) do
    time = now(state)

    state = %{
      state
      | memory_wait:
          MemoryWait.update(
            state.memory_wait,
            time,
            state.memory_blocked? and not state.closing?,
            map_size(state.running)
          )
    }

    deadlines = [
      if(state.options.announce?, do: state.heartbeat_at),
      state.memory_wait.next_at,
      if(state.elastic_needed?, do: state.elastic.next_at)
    ]

    deadline = deadlines |> Enum.reject(&is_nil/1) |> Enum.min(fn -> :infinity end)
    timeout = if deadline == :infinity, do: :infinity, else: max(0, deadline - time)

    if state.memory_wait.since,
      do: event(state, :memory_wait_started, %{retry_at: state.memory_wait.next_at})

    receive do
      message -> state |> pause_wait() |> handle_message(message)
    after
      timeout -> state |> pause_wait() |> retry_due()
    end
  end

  defp pause_wait(state),
    do: %{state | memory_wait: MemoryWait.pause(state.memory_wait, now(state))}

  defp retry_due(state) do
    if state.memory_wait.next_at && now(state) >= state.memory_wait.next_at,
      do: %{
        state
        | memory_wait: MemoryWait.retried(state.memory_wait, now(state)),
          sample_cache: nil
      },
      else: state
  end

  defp memory_reason(state), do: if(state.memory.degraded?, do: :telemetry, else: :memory)

  defp memory_mode(state) do
    cond do
      state.memory.degraded? ->
        :telemetry_hold

      is_integer(state.memory.headroom) ->
        if(Admission.strict?(state.memory), do: :strict, else: :dynamic)

      is_integer(state.budget.explicit_memory_mib) ->
        :caller_ceiling_fallback

      true ->
        :serial_fallback
    end
  end

  defp command_count(state),
    do: Enum.count(state.running, fn {_ref, job} -> job.kind == :command end)

  defp block(state, item, reason, count) do
    if state.block_events[item.index] == reason do
      state
    else
      reasons = Map.update(state.stats.reasons, reason, 1, &(&1 + 1))

      state = %{
        state
        | block_events: Map.put(state.block_events, item.index, reason),
          stats: %{state.stats | reasons: reasons}
      }

      event(
        state,
        :admission_blocked,
        Map.merge(memory_fields(state), %{
          item: item.index,
          stage: item.stage,
          id: item.id,
          reason: reason,
          active: map_size(state.running),
          ready: count,
          pending: count,
          weight: state.weight
        })
      )
    end
  end

  defp memory_fields(state),
    do: %{
      baseline: state.memory.baseline,
      headroom: state.memory.headroom,
      reserved: total_reserved(state),
      sample_debit: state.memory.debit,
      policy: if(Admission.strict?(state.memory), do: :strict, else: :dynamic),
      sample_age_ms: if(state.memory.sample_at, do: max(0, now(state) - state.memory.sample_at))
    }

  defp profile_worker(state, name, %{item: item}) do
    profile_event(state, name, %{item: item.index, id: item.id, kind: item.kind})
  end

  defp profile_worker(state, _name, _job), do: state

  defp profile_event(state, name, fields) do
    if state.internal.profile?, do: event(state, name, fields), else: state
  end

  defp event(state, name, fields) do
    case state.internal.event_sink do
      nil -> :ok
      pid when is_pid(pid) -> send(pid, {:blitz_event, name, fields})
      fun when is_function(fun, 2) -> fun.(name, fields)
    end

    print? =
      (state.options.diagnostics == :trace and name != :memory_wait_started) or
        (state.options.diagnostics == :summary and name in [:run_started, :run_finished])

    if print?, do: IO.puts("Blitz #{name}: #{inspect(Map.delete(fields, :scheduler), limit: 30)}")
    state
  end

  defp update_stats(state, increments) do
    stats =
      Enum.reduce(increments, state.stats, fn {key, value}, acc ->
        Map.update!(acc, key, &(&1 + value))
      end)

    %{state | stats: stats}
  end

  defp output_metrics(state, index, metrics, complete?) do
    state
    |> update_stats(metrics)
    |> event(:output_metrics, Map.merge(metrics, %{item: index, complete?: complete?}))
  end

  defp heartbeat(state) do
    time = now(state)

    if state.options.announce? and time >= state.heartbeat_at do
      IO.puts(
        "Blitz: #{state.completed}/#{MapSet.size(state.accepted)} finished, " <>
          "#{command_count(state)} active, #{length(state.pending)} queued, " <>
          "#{div(time - state.started, 1000)}s elapsed"
      )

      %{state | heartbeat_at: time + 10_000}
    else
      state
    end
  end

  defp provider_call(provider, name, args) when is_atom(provider), do: apply(provider, name, args)

  defp provider_call(provider, name, args) when is_map(provider),
    do: apply(Map.fetch!(provider, name), args)

  defp now(state), do: state.internal.clock.()
end
