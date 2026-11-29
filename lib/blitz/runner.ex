defmodule Blitz.Runner do
  @moduledoc false

  alias Blitz.{
    Admission,
    Command,
    ElasticCPU,
    Error,
    MemoryWait,
    OutputBuffer,
    ProcessExecution,
    Resources,
    Result
  }

  @worker_key {__MODULE__, :workers}
  @registry_key {__MODULE__, :worker_registry}
  @guard_key {__MODULE__, :guards}
  @probe_memory 384

  @spec run([Blitz.stage()], [Blitz.option()]) ::
          {:ok, [[Result.t()]]} | {:error, Error.t(), [[Result.t()]]}
  def run(stages, opts) do
    case run_with_adapter(stages, opts, nil, %{}) do
      {:ok, grouped, _outcomes} -> {:ok, grouped}
      {:error, error, grouped, _outcomes} -> {:error, error, grouped}
    end
  end

  # Only internal callers can inject providers, clocks, sinks and evidence work.
  # Public Blitz.run options always pass through the same strict validator.
  @doc false
  def run_with_adapter(stages, opts, adapter, context, internal \\ []) do
    options = validate_options!(opts) |> Map.new()
    items = items!(stages, adapter, context)

    if items == [] do
      {:ok, Enum.map(stages, fn _stage -> [] end), %{}}
    else
      run_items(stages, items, options, adapter, context, internal)
    end
  end

  defp run_items(stages, items, options, adapter, context, internal) do
    internal =
      Keyword.validate!(internal,
        provider: Resources,
        clock: fn -> System.monotonic_time(:millisecond) end,
        event_sink: nil,
        memory_policy: :dynamic,
        executor: &ProcessExecution.run/2
      )

    internal = Map.new(internal)

    unless internal.memory_policy in [:dynamic, :strict],
      do: raise(ArgumentError, "invalid internal memory policy")

    options = Map.put(options, :group, execution_group!(options, internal))
    budget = provider_call(internal.provider, :detect, [options.budget])
    owner = self()
    token = make_ref()
    registry = :ets.new(:blitz_worker_registry, [:set, :public])

    {pid, ref} =
      spawn_monitor(fn ->
        reply =
          try do
            {:returned,
             schedule(items, budget, options, internal, adapter, context, owner, registry)}
          catch
            kind, reason -> {:raised, kind, reason, __STACKTRACE__}
          end

        send(owner, {token, reply})
      end)

    {results, outcomes} =
      try do
        receive do
          {^token, {:returned, value}} ->
            await_scheduler_down(ref, pid)
            value

          {^token, {:raised, kind, reason, stack}} ->
            await_scheduler_down(ref, pid)
            :erlang.raise(kind, reason, stack)

          {:DOWN, ^ref, :process, ^pid, reason} ->
            exit({:scheduler_crash, reason})
        end
      after
        if Process.alive?(pid) do
          send(pid, {:cancel, owner})
          await_scheduler_down(ref, pid)
        end

        cancel_registered_workers(registry)
        :ets.delete(registry)
      end

    grouped =
      Enum.map(Enum.with_index(stages), fn {_stage, stage_index} ->
        for item <- items,
            item.stage == stage_index,
            result <- Map.get(results, item.index, []),
            do: result
      end)

    flat = List.flatten(grouped)

    if Enum.any?(flat, &Result.failed?/1),
      do: {:error, Error.new(flat), grouped, outcomes},
      else: {:ok, grouped, outcomes}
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

  defp await_scheduler_down(ref, pid) do
    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end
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

  @doc false
  def group_tools_available?, do: ProcessExecution.supported?()

  defp items!(stages, adapter, context) when is_list(stages) do
    {items, _previous} =
      stages
      |> Enum.with_index()
      |> Enum.flat_map(fn
        {%{commands: commands} = stage, number} when is_list(commands) ->
          unless Map.keys(stage) -- [:commands, :task] == [],
            do: raise(ArgumentError, "stage accepts only :commands and optional :task")

          commands = Enum.map(commands, &Command.new/1)
          ids = Enum.map(commands, & &1.id)
          if ids != Enum.uniq(ids), do: raise(ArgumentError, "duplicate id in stage #{number}")
          Enum.map(commands, &{number, Map.get(stage, :task), &1})

        _ ->
          raise(ArgumentError, "expected stage with a commands list")
      end)
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {{stage, task, command}, index}, previous ->
        {%{
           stage: stage,
           task: task,
           index: index,
           command: command,
           predecessor: previous[command.id]
         }, Map.put(previous, command.id, index)}
      end)

    scopes =
      Map.new(items, fn item ->
        scope =
          if adapter && function_exported?(adapter, :conflict, 2),
            do: adapter.conflict(item, context),
            else: %{reads: [], writes: []}

        {item.index, scope}
      end)

    Enum.map(items, fn item ->
      dependencies =
        for before <- items,
            before.index < item.index,
            conflicting?(scopes[before.index], scopes[item.index]),
            do: before.index

      item |> Map.put(:conflicts, dependencies) |> Map.put(:scope, scopes[item.index])
    end)
  end

  defp items!(_stages, _adapter, _context), do: raise(ArgumentError, "expected a list of stages")

  defp conflicting?(a, b) do
    a_writes = Map.get(a, :writes, [])
    b_writes = Map.get(b, :writes, [])
    a_reads = Map.get(a, :reads, [])
    b_reads = Map.get(b, :reads, [])

    intersects?(a_writes, b_reads) or intersects?(a_writes, b_writes) or
      intersects?(b_writes, a_reads)
  end

  defp intersects?(%MapSet{} = values, other), do: intersects?(MapSet.to_list(values), other)
  defp intersects?(other, %MapSet{} = values), do: intersects?(other, MapSet.to_list(values))
  defp intersects?([], _other), do: false
  defp intersects?(_other, []), do: false
  defp intersects?(:all, _other), do: true
  defp intersects?(_other, :all), do: true
  defp intersects?(a, b), do: Enum.any?(a, fn left -> Enum.any?(b, &scope_overlap?(left, &1)) end)

  defp scope_overlap?({:root, left}, {:root, right}),
    do: within?(left, right) or within?(right, left)

  defp scope_overlap?({:root, root}, {:file, file}), do: within?(file, root)
  defp scope_overlap?({:file, file}, {:root, root}), do: within?(file, root)
  defp scope_overlap?(left, right), do: left == right
  defp within?(file, root), do: file == root or String.starts_with?(file, root <> "/")
  defp writer?(scope), do: Map.get(scope, :writes, []) not in [[], MapSet.new()]

  defp schedule(items, budget, options, internal, adapter, context, owner, registry) do
    Process.flag(:trap_exit, true)
    monitor = Process.monitor(owner)
    store = :ets.new(__MODULE__, [:set, :public])
    Process.put(@worker_key, %{})
    Process.put(@registry_key, registry)
    Process.put(@guard_key, %{})
    started = internal.clock.()
    memory = Admission.new(budget, internal.memory_policy)

    memory =
      case budget.initial_sample do
        nil -> memory
        sample -> Admission.observe(memory, sample, 0, 0)
      end

    state = %{
      pending: Enum.sort_by(items, &{-&1.command.resources.priority, &1.index}),
      items: Map.new(items, &{&1.index, &1}),
      scopes: Map.new(items, &{&1.index, &1.scope}),
      initial_scopes: Map.new(items, &{&1.index, &1.scope}),
      current_scopes: MapSet.new(),
      deferred_preparation: MapSet.new(),
      running: %{},
      cleanup_replies: %{},
      prepared: %{},
      finalizing: [],
      results: %{},
      prerequisites: %{},
      outcomes: %{},
      output_metric_items: MapSet.new(),
      output_metric_data: %{},
      success: MapSet.new(),
      blocked_ids: MapSet.new(),
      failed?: false,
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
      adapter: adapter,
      context: context,
      tail_store: store,
      owner: owner,
      monitor: monitor,
      started: started,
      heartbeat_at: started + 10_000,
      sample_cache: nil,
      memory_sample_ref: nil,
      sample_ready?: false,
      last_psi_at: nil,
      total: length(items),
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
        preparation_ms: 0,
        verification_ms: 0,
        output_chunks: 0,
        output_bytes: 0,
        output_lines: 0,
        output_emit_us: 0,
        output_io_us: 0,
        reasons: %{}
      }
    }

    try do
      run_schedule(state)
    after
      cancel_workers()

      if adapter && function_exported?(adapter, :close_inspector, 1),
        do: adapter.close_inspector(context)

      await_guards()
      Process.demonitor(monitor, [:flush])
      :ets.delete(store)
      Process.delete(@worker_key)
      Process.delete(@registry_key)
      Process.delete(@guard_key)
    end
  end

  defp run_schedule(state) do
    budget = state.budget

    if state.options.announce? do
      available = Resources.initial_available_mib(budget)

      IO.puts(
        "Blitz: #{budget.cpu_millicpus} mCPU, " <>
          "#{available || "unknown"} MiB available, #{state.total} commands; admission=advisory"
      )
    end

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
        total: state.total,
        scheduler: self()
      })

    state = loop(state)

    state =
      event(
        state,
        :run_finished,
        Map.merge(state.stats, %{
          elapsed_ms: now(state) - state.started,
          actual_count:
            Enum.sum(Enum.map(state.results, fn {_index, results} -> length(results) end)),
          skipped: state.stats.skipped,
          memory_wait_ms: MemoryWait.charge(state.memory_wait, now(state)).used
        })
      )

    outcomes =
      Map.new(state.outcomes, fn {index, outcome} ->
        case Map.get(state.prerequisites, index, []) do
          [] -> {index, outcome}
          prerequisites -> {index, Map.put(outcome, :prerequisites, prerequisites)}
        end
      end)

    {state.results, outcomes}
  end

  defp loop(state) do
    state = state |> poll() |> prune() |> mark_ready() |> heartbeat()

    if done?(state), do: state, else: continue(state)
  end

  defp continue(state) do
    prior_outcomes = map_size(state.outcomes)
    state = state |> admission_pass() |> prune() |> mark_ready()

    cond do
      done?(state) -> state
      map_size(state.outcomes) > prior_outcomes and map_size(state.running) == 0 -> loop(state)
      state.finalizing != [] and map_size(state.running) == 0 -> loop(state)
      impossible?(state) -> state |> impossible_failure() |> loop()
      true -> state |> await() |> loop()
    end
  end

  defp done?(state),
    do: state.pending == [] and map_size(state.running) == 0 and state.finalizing == []

  defp admission_pass(state) do
    state = %{state | memory_blocked?: false, elastic_needed?: false}
    needs_sample? = needs_memory_sample?(state)
    state = if needs_sample?, do: sample_memory(state), else: state

    if state.memory_sample_ref do
      state
    else
      state = maybe_internal(state, :finish)
      state = admit_commands(state)
      state = maybe_internal(state, :prepare)
      state = maybe_elastic(state)
      state = expire_memory_wait(state)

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
    internal_ready? = state.finalizing != [] and free >= min(1000, state.budget.cpu_millicpus)

    internal_ready? or
      Enum.any?(state.pending, fn item ->
        {cpu, ready?} = memory_sample_candidate(state, item)
        ready? and (cpu <= free or elastic_memory_candidate?(state, cpu))
      end)
  end

  defp memory_sample_candidate(state, item) do
    prepared = state.prepared[item.index]

    if state.adapter && is_nil(prepared) do
      {min(1000, state.budget.cpu_millicpus), prepare_ready?(item, state)}
    else
      command = if prepared, do: prepared.command, else: item.command

      {Admission.effective_cpu(command.resources.cpu, state.budget.cpu_millicpus),
       ready?(item, state)}
    end
  end

  defp elastic_memory_candidate?(state, cpu),
    do: elastic_enabled?(state) and in_elastic_envelope?(state, cpu)

  defp elastic_enabled?(state),
    do: state.options.elastic_cpu? and is_nil(state.budget.explicit_cpu_millicpus)

  defp in_elastic_envelope?(state, cpu),
    do: state.weight + cpu <= ElasticCPU.envelope(state.budget.cpu_millicpus)

  defp stopping?(state), do: state.failed? and state.options.fail_fast?

  defp mark_ready(state) do
    at = now(state)

    ready_at =
      Enum.reduce(state.pending, state.ready_at, fn item, acc ->
        eligible? =
          if state.adapter && not Map.has_key?(state.prepared, item.index),
            do: prepare_ready?(item, state),
            else: ready?(item, state)

        if eligible?, do: Map.put_new(acc, item.index, at), else: acc
      end)

    %{state | ready_at: ready_at}
  end

  defp ready?(item, state) do
    (is_nil(item.predecessor) or MapSet.member?(state.success, item.predecessor)) and
      Enum.all?(item.conflicts, &Map.has_key?(state.outcomes, &1)) and
      earlier_scopes_known?(item, state) and writer_can_start?(item, state)
  end

  defp split_preparation?(state),
    do: state.adapter != nil and function_exported?(state.adapter, :before_command, 2)

  # Scope discovery is speculative; a writer cannot overtake a still-running
  # observation. Publication and revocation happen only at actual admission.
  defp writer_can_start?(item, state) do
    not split_preparation?(state) or not writer?(state.scopes[item.index]) or
      (not Enum.any?(state.running, fn {_ref, job} ->
         job.kind == :prepare or
           (job.kind in [:command, :finish] and
              conflicting?(state.scopes[item.index], state.scopes[job.item.index]))
       end) and
         not Enum.any?(state.finalizing, fn entry ->
           conflicting?(state.scopes[item.index], state.scopes[entry.item.index])
         end))
  end

  defp earlier_scopes_known?(item, state) do
    is_nil(state.adapter) or not writer?(state.scopes[item.index]) or
      Enum.all?(state.items, fn {index, _prior} ->
        index >= item.index or Map.has_key?(state.outcomes, index) or
          MapSet.member?(state.current_scopes, index)
      end)
  end

  # Inspection itself is a reader. It can establish that a conditional fetch is
  # unnecessary while earlier readers are active. A real writer is prepared
  # again after any earlier conflicting reader resolves, so pending revocation
  # cannot be overtaken by that reader's subsequent pass publication.
  defp prepare_ready?(item, state) do
    predecessor? = is_nil(item.predecessor) or MapSet.member?(state.success, item.predecessor)

    predecessor? and observation_ready?(item, state)
  end

  defp observation_ready?(item, state) do
    inspection_safe? = Map.get(state.scopes[item.index], :prepare_read_only?, true)

    if split_preparation?(state) do
      not preparing?(item, state) and not active_writer?(state) and
        earlier_observations_allow?(item, state) and
        (inspection_safe? or exclusive_preparation?(item, state))
    else
      deferred? = MapSet.member?(state.deferred_preparation, item.index)

      earlier_writers_resolved?(item, state) and
        ((not deferred? and inspection_safe?) or ready?(item, state))
    end
  end

  defp exclusive_preparation?(item, state),
    do: ready?(item, state) and map_size(state.running) == 0 and state.finalizing == []

  defp preparing?(item, state),
    do:
      Enum.any?(state.running, fn {_ref, job} ->
        job.kind == :prepare and job.item.index == item.index
      end)

  defp active_writer?(state) do
    Enum.any?(state.running, fn {_ref, job} ->
      job.kind in [:command, :finish] and writer?(state.scopes[job.item.index])
    end) or Enum.any?(state.finalizing, &writer?(state.scopes[&1.item.index]))
  end

  defp earlier_observations_allow?(item, state) do
    Enum.all?(state.items, fn {index, _prior} ->
      scope = state.scopes[index]

      index >= item.index or Map.has_key?(state.outcomes, index) or
        (Map.get(scope, :prepare_read_only?, true) and
           (not MapSet.member?(state.current_scopes, index) or
              not writer?(scope) or not conflicting?(scope, state.scopes[item.index])))
    end)
  end

  defp earlier_writers_resolved?(item, state) do
    Enum.all?(state.items, fn {index, _prior} ->
      scope = state.scopes[index]

      index >= item.index or Map.has_key?(state.outcomes, index) or not writer?(scope) or
        (MapSet.member?(state.current_scopes, index) and
           not conflicting?(scope, state.scopes[item.index]))
    end)
  end

  defp prune(state) do
    failed_preparations =
      state.running
      |> Enum.filter(fn {_ref, job} ->
        job.kind == :prepare and Map.get(job, :failed?, false)
      end)
      |> MapSet.new(fn {_ref, job} -> job.item.index end)

    {blocked, pending} =
      Enum.split_with(state.pending, fn item ->
        not MapSet.member?(failed_preparations, item.index) and
          (MapSet.member?(state.blocked_ids, item.command.id) or
             (state.failed? and state.options.fail_fast?))
      end)

    outcomes =
      Enum.reduce(blocked, state.outcomes, fn item, acc ->
        Map.put(acc, item.index, %{status: :blocked, result: nil, metadata: %{}})
      end)

    prepared = Enum.reduce(blocked, state.prepared, &Map.delete(&2, &1.index))
    state = %{state | pending: pending, outcomes: outcomes, prepared: prepared}
    indexes = MapSet.new(blocked, & &1.index)

    Enum.reduce(state.running, state, fn {ref, job}, acc ->
      if job.kind == :prepare and MapSet.member?(indexes, job.item.index),
        do: cancel_preparation(acc, ref, job),
        else: acc
    end)
  end

  defp cancel_preparation(state, ref, job) do
    Process.unlink(job.pid)
    Process.exit(job.pid, :kill)
    # Keep its reservation until DOWN and every owned process guardian's cleanup
    # acknowledgement. A canceled inspector must not overlap the next worker.
    replies =
      if Map.has_key?(state.cleanup_replies, ref),
        do: Map.put(state.cleanup_replies, ref, :canceled),
        else: state.cleanup_replies

    %{
      state
      | running: Map.put(state.running, ref, Map.put(job, :canceled?, true)),
        cleanup_replies: replies
    }
  end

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
        apply_memory_sample(state, cached, 0, false, pressure?, time)

      state.budget.platform == {:unix, :darwin} ->
        start_memory_sample(state, pressure?, time)

      true ->
        sample =
          provider_call(state.internal.provider, :sample, [state.budget, [pressure?: pressure?]])

        apply_memory_sample(state, sample, max(0, now(state) - started), true, pressure?, time)
    end
  end

  defp reusable_sample?(state, cached, time) do
    state.budget.platform == {:unix, :darwin} and not is_nil(cached) and
      cached.status == :ok and time - cached.observed_at <= 250 and
      map_size(state.running) > 0 and is_nil(state.memory_wait.next_at)
  end

  defp start_memory_sample(state, pressure?, time) do
    provider = state.internal.provider
    budget = state.budget

    task =
      start_worker(fn -> provider_call(provider, :sample, [budget, [pressure?: pressure?]]) end)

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
    sample = provider_call(state.internal.provider, :sample, [budget, []])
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

  defp admit_commands(state) do
    Enum.reduce(state.pending, state, fn item, acc ->
      cond do
        not Enum.any?(acc.pending, &(&1.index == item.index)) ->
          acc

        not ready?(item, acc) ->
          block(acc, item, dependency_reason(item, acc))

        acc.failed? and acc.options.fail_fast? ->
          prune(acc)

        is_nil(acc.adapter) ->
          consider_command(acc, item, %{command: item.command, metadata: %{}, waited?: false})

        prepared = acc.prepared[item.index] ->
          admit_prepared(acc, item, prepared)

        true ->
          acc
      end
    end)
  end

  defp admit_prepared(state, item, %{skip?: true, metadata: metadata}),
    do: skip_prepared(state, item, metadata)

  defp admit_prepared(state, item, prepared), do: consider_command(state, item, prepared)

  defp consider_command(state, item, prepared) do
    command = prepared.command
    demand = command.resources.memory_mib
    cpu = Admission.effective_cpu(command.resources.cpu, state.budget.cpu_millicpus)
    cpu_ok? = cpu <= Admission.free_cpu(state.budget.cpu_millicpus, state.weight)

    memory_ok? = fits_memory?(state, demand)

    if state.adapter != nil and prepared.waited? and memory_ok? do
      %{state | prepared: Map.delete(state.prepared, item.index)}
    else
      admit_command(state, item, prepared, cpu, cpu_ok?, memory_ok?)
    end
  end

  defp admit_command(state, item, prepared, cpu, cpu_ok?, memory_ok?) do
    demand = prepared.command.resources.memory_mib

    case Admission.feasibility(demand, state.budget, state.memory) do
      {:error, reason, message} ->
        admission_failure(state, item, prepared, reason, message)

      :ok when cpu_ok? and memory_ok? ->
        launch_command(state, item, prepared, cpu, :nominal)

      :ok when cpu_ok? ->
        state |> recycle_idle_inspector() |> wait_for_admission(item, prepared, true)

      :ok ->
        wait_for_admission(state, item, prepared, false)
    end
  end

  defp fits_memory?(state, demand),
    do:
      Admission.fits?(
        demand,
        state.memory,
        state.budget,
        total_reserved(state),
        active_reservations(state)
      )

  # A retained inspector uses the same probe reservation while idle. Transfer
  # that commitment to the next preparation/finalization rather than charging
  # it twice; an idle service never prevents an actual command from progressing.
  defp retained_memory(state) do
    if not is_nil(state.adapter) and function_exported?(state.adapter, :inspector_retained?, 1) and
         state.adapter.inspector_retained?(state.context) and
         not Enum.any?(state.running, fn {_ref, job} ->
           job.kind in [:prepare, :finish] and job.memory > 0
         end),
       do: @probe_memory,
       else: 0
  end

  defp total_reserved(state), do: state.reserved + retained_memory(state)

  defp active_reservations(state),
    do: map_size(state.running) + if(retained_memory(state) > 0, do: 1, else: 0)

  defp recycle_idle_inspector(state) do
    if retained_memory(state) > 0 do
      state.adapter.close_inspector(state.context)
      %{state | sample_cache: nil, sample_ready?: false}
    else
      state
    end
  end

  defp wait_for_admission(state, item, prepared, true) do
    state = %{block(state, item, memory_reason(state)) | memory_blocked?: true}

    if state.adapter do
      %{state | prepared: Map.put(state.prepared, item.index, %{prepared | waited?: true})}
    else
      state
    end
  end

  defp wait_for_admission(state, item, _prepared, false), do: block(state, item, :cpu)

  defp maybe_internal(%{adapter: nil} = state, _kind), do: state

  defp maybe_internal(state, kind) do
    cond do
      not split_preparation?(state) and internal_busy?(state) ->
        state

      kind == :finish and state.finalizing != [] ->
        [entry | _] =
          Enum.sort_by(state.finalizing, &{not Result.failed?(&1.result), &1.item.index})

        launch_internal_batch(state, :finish, entry)

      kind == :prepare and state.finalizing == [] and
          not stopping?(state) ->
        prepare_next(state)

      true ->
        state
    end
  end

  defp prepare_next(state) do
    item =
      Enum.find(
        state.pending,
        &(prepare_ready?(&1, state) and not Map.has_key?(state.prepared, &1.index))
      )

    cond do
      item ->
        launch_internal_batch(state, :prepare, %{item: item})

      split_preparation?(state) ->
        # Resolve an earlier unknown scope only when it is blocking a prepared
        # later occurrence. Do not authorize its evidence before its own
        # predecessor completes.
        speculative = Enum.find(state.pending, &discover_scope?(&1, state))

        if speculative,
          do: launch_internal_batch(state, :prepare, %{item: speculative, speculative?: true}),
          else: state

      true ->
        state
    end
  end

  defp discover_scope?(candidate, state) do
    unresolved_read_predecessor?(candidate.predecessor, state) and
      not MapSet.member?(state.current_scopes, candidate.index) and
      not preparing?(candidate, state) and not active_writer?(state) and
      Map.get(state.scopes[candidate.index], :prepare_read_only?, true) and
      earlier_observations_allow?(candidate, state) and
      Enum.any?(state.prepared, fn {index, _} -> index > candidate.index end)
  end

  defp unresolved_read_predecessor?(nil, _state), do: false

  defp unresolved_read_predecessor?(predecessor, state) do
    not MapSet.member?(state.success, predecessor) and
      MapSet.member?(state.current_scopes, predecessor) and not writer?(state.scopes[predecessor])
  end

  defp launch_internal_batch(state, kind, entry) do
    next = launch_internal_if_fit(state, kind, entry)

    if split_preparation?(state) and map_size(next.running) > map_size(state.running),
      do: maybe_internal(next, kind),
      else: next
  end

  defp internal_busy?(state),
    do: Enum.any?(state.running, fn {_ref, job} -> job.kind != :command end)

  defp launch_internal_if_fit(state, kind, entry) do
    cpu = min(1000, state.budget.cpu_millicpus)
    cpu_ok? = cpu <= Admission.free_cpu(state.budget.cpu_millicpus, state.weight)
    known? = live_headroom?(state)

    demand = @probe_memory - retained_memory(state)
    memory_ok? = known? and fits_memory?(state, demand)
    state = if memory_ok?, do: state, else: recycle_idle_inspector(state)

    case {cpu_ok?, memory_ok?, map_size(state.running) == 0} do
      {false, _, _} ->
        block(state, entry.item, :cpu)

      {true, true, _} ->
        launch_internal(state, kind, entry, cpu, @probe_memory, true)

      {true, false, true} ->
        launch_internal(state, kind, entry, cpu, 0, false)

      {true, false, false} ->
        %{block(state, entry.item, memory_reason(state)) | memory_blocked?: true}
    end
  end

  defp launch_internal(state, kind, entry, cpu, memory, inspection?) do
    transferred = if memory > 0, do: retained_memory(state), else: 0
    context = Map.put(state.context, :inspection_available?, inspection?)
    adapter = state.adapter

    task =
      start_worker(fn ->
        case kind do
          :prepare -> adapter.prepare(entry.item, context)
          :finish -> adapter.finish(entry.item, entry.result, entry.metadata, context)
        end
      end)

    job = %{
      kind: kind,
      item: entry.item,
      entry: entry,
      cpu: cpu,
      memory: memory,
      transferred_memory: transferred,
      started: now(state),
      pid: task.pid
    }

    state = reserve(state, task.ref, job)

    state =
      if kind == :finish,
        do: %{
          state
          | finalizing:
              Enum.reject(
                state.finalizing,
                &(&1.item.index == entry.item.index)
              )
        },
        else: state

    event(state, :admitted, %{
      item: entry.item.index,
      stage: entry.item.stage,
      id: entry.item.command.id,
      kind: kind,
      mode: :nominal,
      cpu_millicpus: cpu,
      memory_mib: memory,
      inspection_available?: inspection?,
      memory_mode: memory_mode(state),
      weight: state.weight,
      reserved: total_reserved(state)
    })
  end

  defp launch_command(state, item, prepared, cpu, mode) do
    command = prepared.command

    options =
      state.options
      |> Map.put(:tail_store, state.tail_store)
      |> Map.put(:tail_store_key, item.index)
      |> Map.put(:output_event_sink, self())

    executor = state.internal.executor
    adapter = state.adapter
    context = state.context
    split? = split_preparation?(state)

    task =
      start_worker(fn ->
        if split?, do: adapter.before_command(prepared.metadata, context)
        executor.(command, options)
      end)

    queue_wait = max(0, now(state) - Map.get(state.ready_at, item.index, now(state)))

    job = %{
      kind: :command,
      item: %{item | command: command},
      metadata: prepared.metadata,
      cpu: cpu,
      memory: command.resources.memory_mib,
      started: now(state),
      pid: task.pid,
      queue_wait_ms: queue_wait
    }

    state = state |> remove_pending(item) |> reserve(task.ref, job)
    state = state |> update_stats(%{admitted: 1, elastic: if(mode == :elastic, do: 1, else: 0)})

    event(state, :admitted, %{
      item: item.index,
      stage: item.stage,
      id: command.id,
      kind: :command,
      mode: mode,
      cpu_millicpus: cpu,
      memory_mib: job.memory,
      queue_wait_ms: queue_wait,
      weight: state.weight,
      reserved: total_reserved(state),
      memory_mode: memory_mode(state)
    })
  end

  defp reserve(state, ref, job) do
    transferred = Map.get(job, :transferred_memory, 0)

    state = %{
      state
      | running: Map.put(state.running, ref, job),
        weight: state.weight + job.cpu,
        reserved: state.reserved + job.memory,
        memory: Admission.debit(state.memory, job.memory - transferred),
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
      elastic_enabled?(state) and state.budget.platform == {:unix, :linux} and
        map_size(state.running) > 0 and live_headroom?(state)

    case allowed? && elastic_candidate(state) do
      {item, prepared, cpu} -> admit_elastic(state, item, prepared, cpu)
      _none -> %{state | elastic: ElasticCPU.suspend(state.elastic)}
    end
  end

  defp admit_elastic(state, item, prepared, cpu) do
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
      launch_command(state, item, prepared, cpu, :elastic)
    else
      state
    end
  end

  defp elastic_candidate(state) do
    Enum.find_value(state.pending, fn item ->
      with %{waited?: false} = prepared <- prepared_command(state, item),
           true <- ready?(item, state) and not stopping?(state) do
        elastic_fit(state, item, prepared)
      else
        _ -> nil
      end
    end)
  end

  defp elastic_fit(state, item, prepared) do
    demand = prepared.command.resources
    cpu = Admission.effective_cpu(demand.cpu, state.budget.cpu_millicpus)

    if cpu > Admission.free_cpu(state.budget.cpu_millicpus, state.weight) and
         in_elastic_envelope?(state, cpu) and fits_memory?(state, demand.memory_mib),
       do: {item, prepared, cpu}
  end

  defp prepared_command(%{adapter: nil}, item),
    do: %{command: item.command, metadata: %{}, waited?: false}

  defp prepared_command(state, item) do
    case state.prepared[item.index] do
      %{skip?: true} -> nil
      prepared -> prepared
    end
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
         MemoryWait.exhausted?(state.memory_wait, now(state)) do
      Enum.reduce(state.pending, state, &expire_waiting_command/2)
    else
      state
    end
  end

  defp expire_waiting_command(item, state) do
    prepared = prepared_command(state, item)

    if prepared != nil and ready?(item, state) and not stopping?(state) and
         not fits_memory?(state, prepared.command.resources.memory_mib) do
      reason =
        if state.memory.degraded?, do: :memory_telemetry_timeout, else: :memory_headroom_timeout

      admission_failure(
        state,
        item,
        prepared,
        reason,
        "#{reason}: shared memory wait allowance (#{state.options.memory_wait_timeout}ms) exhausted"
      )
    else
      state
    end
  end

  defp admission_failure(state, item, prepared, reason, message) do
    wait = max(0, now(state) - Map.get(state.ready_at, item.index, now(state)))
    result = Result.admission_error(prepared.command, reason, message, wait)
    ProcessExecution.announce_completion(result, state.options)

    state
    |> remove_pending(item)
    |> observed_result(%{item | command: prepared.command}, result, prepared.metadata)
  end

  defp remove_pending(state, item),
    do: %{
      state
      | pending: Enum.reject(state.pending, &(&1.index == item.index)),
        prepared: Map.delete(state.prepared, item.index)
    }

  defp observed_result(state, item, result, metadata) do
    state =
      if Result.failed?(result),
        do: %{state | failed?: true, blocked_ids: MapSet.put(state.blocked_ids, item.command.id)},
        else: state

    state =
      event(state, :completed, %{
        item: item.index,
        stage: item.stage,
        id: result.id,
        duration_ms: result.duration_ms,
        queue_wait_ms: result.queue_wait_ms,
        failure_kind: result.failure_kind,
        admission_reason: result.admission_reason
      })

    if state.adapter do
      %{
        state
        | finalizing: [%{item: item, result: result, metadata: metadata} | state.finalizing]
      }
    else
      finalize(state, item, result, metadata)
    end
  end

  defp finalize(state, item, result, metadata) do
    failed? = Result.failed?(result)
    results = Map.update(state.results, item.index, [result], &(&1 ++ [result]))
    state = %{state | results: results}

    if not failed? and is_map(metadata) and Map.get(metadata, :prerequisite?, false) do
      reprepare_after_prerequisite(state, item, result, metadata)
    else
      terminal(state, item, result, metadata, failed?)
    end
  end

  defp reprepare_after_prerequisite(state, item, result, metadata) do
    outcome = %{status: :executed, result: result, metadata: metadata}
    state = invalidate_after_writer(state, item)
    original = Map.put(state.items[item.index], :prerequisite_done?, true)

    state = %{
      state
      | prerequisites: Map.update(state.prerequisites, item.index, [outcome], &(&1 ++ [outcome])),
        items: Map.put(state.items, item.index, original),
        pending:
          Enum.sort_by([original | state.pending], &{-&1.command.resources.priority, &1.index}),
        current_scopes: MapSet.delete(state.current_scopes, item.index),
        scopes: Map.put(state.scopes, item.index, state.initial_scopes[item.index])
    }

    refresh_conflicts(state, item.index)
  end

  defp terminal(state, item, result, metadata, failed?) do
    state =
      if is_map(metadata) and Map.get(metadata, :observation_changed?, false) do
        scope = state.scopes[item.index]
        %{state | scopes: Map.put(state.scopes, item.index, %{scope | writes: :all})}
      else
        state
      end

    %{
      state
      | outcomes:
          Map.put(state.outcomes, item.index, %{
            status: :executed,
            result: result,
            metadata: metadata
          }),
        success: if(failed?, do: state.success, else: MapSet.put(state.success, item.index)),
        failed?: state.failed? or failed?,
        blocked_ids:
          if(failed?, do: MapSet.put(state.blocked_ids, item.command.id), else: state.blocked_ids)
    }
    |> invalidate_after_writer(item)
  end

  defp complete_worker(state, ref, reply) do
    job = Map.fetch!(state.running, ref)
    reply = if Map.get(job, :canceled?, false), do: :canceled, else: reply

    state =
      if failed_reply?(job.kind, reply),
        do: %{
          state
          | failed?: true,
            blocked_ids: MapSet.put(state.blocked_ids, job.item.command.id),
            running: Map.put(state.running, ref, Map.put(job, :failed?, true))
        },
        else: state

    if worker_has_guards?(job.pid) do
      # A worker can die before its independent guardian finishes killing its
      # process group. Keep both reservation and dependency/conflict fences until
      # that acknowledgement, while still servicing all other workers and timers.
      %{state | cleanup_replies: Map.put(state.cleanup_replies, ref, reply)}
    else
      finish_worker(state, ref, reply)
    end
  end

  defp failed_reply?(:resource_sample, _reply), do: false
  defp failed_reply?(:prepare, :canceled), do: false
  defp failed_reply?(:command, {:ok, %Result{} = result}), do: Result.failed?(result)

  defp failed_reply?(:prepare, {:ok, {tag, _command, _metadata}})
       when tag in [:run, :run_prerequisite] do
    false
  end

  defp failed_reply?(:prepare, {:ok, {:skip, _metadata}}), do: false

  defp failed_reply?(:prepare, {:ok, {:error, %Result{} = result, _metadata}}),
    do: Result.failed?(result)

  defp failed_reply?(:finish, {:ok, {tag, %Result{} = result, _metadata}})
       when tag in [:ok, :error],
       do: Result.failed?(result)

  defp failed_reply?(_kind, _reply), do: true

  defp finish_worker(state, ref, reply) do
    {job, running} = Map.pop!(state.running, ref)
    forget_worker(ref)

    state = %{
      state
      | running: running,
        weight: state.weight - job.cpu,
        reserved: state.reserved - job.memory,
        cleanup_replies: Map.delete(state.cleanup_replies, ref),
        sample_cache: if(map_size(running) == 0, do: nil, else: state.sample_cache)
    }

    handle_worker_reply(state, job, reply)
  end

  defp handle_worker_reply(state, job, reply) do
    case {job.kind, reply} do
      {:prepare, :canceled} ->
        state

      {:resource_sample, outcome} ->
        finish_resource_sample(state, job, outcome)

      {:command, {:ok, %Result{} = result}} ->
        state =
          output_metrics(
            state,
            job.item.index,
            OutputBuffer.metrics_from_store(state.tail_store, job.item.index),
            true
          )

        OutputBuffer.clear_store(state.tail_store, job.item.index)
        result = %{result | queue_wait_ms: job.queue_wait_ms}
        observed_result(state, job.item, result, job.metadata)

      {:prepare, {:ok, {tag, command, metadata}}} when tag in [:run, :run_prerequisite] ->
        prepared_outcome(state, job, {:run, Command.new(command)}, metadata)

      {:prepare, {:ok, {:skip, metadata}}} ->
        prepared_outcome(state, job, :skip, metadata)

      {:prepare, {:ok, {:error, %Result{} = result, metadata}}} ->
        state |> remove_pending(job.item) |> observed_result(job.item, result, metadata)

      {:finish, {:ok, {tag, %Result{} = result, metadata}}} when tag in [:ok, :error] ->
        state
        |> update_stats(%{verification_ms: max(0, now(state) - job.started)})
        |> finalize(job.item, result, metadata)

      _ ->
        worker_failure(state, job, reply)
    end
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

  defp prepared_outcome(state, job, outcome, metadata) do
    scope =
      if function_exported?(state.adapter, :prepared_conflict, 3),
        do: state.adapter.prepared_conflict(job.item, metadata, state.context),
        else: state.scopes[job.item.index]

    state = %{
      state
      | scopes: Map.put(state.scopes, job.item.index, scope),
        current_scopes: MapSet.put(state.current_scopes, job.item.index)
    }

    state =
      state
      |> refresh_conflicts(job.item.index)
      |> update_stats(%{preparation_ms: max(0, now(state) - job.started)})

    item = state.items[job.item.index]

    if Map.get(job.entry, :speculative?, false) do
      state
    else
      retain_prepared(state, item, outcome, metadata)
    end
  end

  defp retain_prepared(state, item, outcome, metadata) do
    if split_preparation?(state) or ready?(item, state) do
      state = %{
        state
        | deferred_preparation: MapSet.delete(state.deferred_preparation, item.index)
      }

      case outcome do
        {:run, command} ->
          prepared = %{command: command, metadata: metadata, waited?: false}
          %{state | prepared: Map.put(state.prepared, item.index, prepared)}

        :skip ->
          retain_skip(state, item, metadata)
      end
    else
      %{state | deferred_preparation: MapSet.put(state.deferred_preparation, item.index)}
    end
  end

  defp retain_skip(state, item, metadata) do
    if split_preparation?(state) do
      prepared = %{command: item.command, metadata: metadata, waited?: false, skip?: true}
      %{state | prepared: Map.put(state.prepared, item.index, prepared)}
    else
      skip_prepared(state, item, metadata)
    end
  end

  defp skip_prepared(state, item, metadata) do
    state = state |> remove_pending(item) |> update_stats(%{skipped: 1})

    %{
      state
      | outcomes:
          Map.put(state.outcomes, item.index, %{
            status: :skipped,
            result: nil,
            metadata: metadata
          }),
        success: MapSet.put(state.success, item.index)
    }
  end

  # One changed scope affects only edges incident to that item.
  defp refresh_conflicts(state, changed) do
    items =
      Map.new(state.items, fn {index, item} ->
        conflicts = updated_conflicts(item, changed, state.scopes)
        {index, %{item | conflicts: Enum.sort(conflicts), scope: state.scopes[index]}}
      end)

    %{state | items: items, pending: Enum.map(state.pending, &items[&1.index])}
  end

  defp updated_conflicts(%{index: changed}, changed, scopes) do
    for {before, prior} <- scopes,
        before < changed and conflicting?(prior, scopes[changed]),
        do: before
  end

  defp updated_conflicts(%{index: index, conflicts: conflicts}, changed, scopes)
       when index > changed do
    prior = List.delete(conflicts, changed)
    if conflicting?(scopes[changed], scopes[index]), do: [changed | prior], else: prior
  end

  defp updated_conflicts(item, _changed, _scopes), do: item.conflicts

  defp invalidate_after_writer(state, item) do
    if state.adapter && writer?(state.scopes[item.index]) do
      pending =
        state.pending
        |> Enum.filter(fn candidate ->
          not split_preparation?(state) or
            conflicting?(state.scopes[item.index], state.scopes[candidate.index])
        end)
        |> MapSet.new(& &1.index)

      next = %{
        state
        | prepared: Map.drop(state.prepared, MapSet.to_list(pending)),
          current_scopes: MapSet.difference(state.current_scopes, pending),
          deferred_preparation: MapSet.difference(state.deferred_preparation, pending)
      }

      reset_discovered_scopes(next, pending)
    else
      state
    end
  end

  defp reset_discovered_scopes(state, pending) do
    if split_preparation?(state) do
      Enum.reduce(pending, state, fn index, acc ->
        acc = %{acc | scopes: Map.put(acc.scopes, index, acc.initial_scopes[index])}
        refresh_conflicts(acc, index)
      end)
    else
      state
    end
  end

  defp worker_failure(state, job, reply) do
    reason =
      case reply do
        {:crash, reason} -> Exception.format_banner(:exit, reason)
        {:raised, kind, reason, stack} -> Exception.format(kind, reason, stack)
        other -> "invalid internal worker response: #{inspect(other, limit: 10)}"
      end

    case job.kind do
      :command ->
        tail = OutputBuffer.tail_from_store(state.tail_store, job.item.index)

        state =
          output_metrics(
            state,
            job.item.index,
            OutputBuffer.metrics_from_store(state.tail_store, job.item.index),
            false
          )

        result =
          Result.worker_crash(job.item.command, max(0, now(state) - job.started), tail, reason)

        result = %{result | queue_wait_ms: job.queue_wait_ms}
        OutputBuffer.clear_store(state.tail_store, job.item.index)
        ProcessExecution.announce_completion(result, state.options)
        observed_result(state, job.item, result, job.metadata)

      :prepare ->
        result = Result.startup_error(job.item.command, 0, [], "preparation failed: " <> reason)
        state |> remove_pending(job.item) |> finalize(job.item, result, %{})

      :finish ->
        result = %{
          job.entry.result
          | failure_kind: :startup_error,
            failure_reason: "evidence finalization failed: " <> reason
        }

        finalize(state, job.item, result, job.entry.metadata)
    end
  end

  defp start_worker(fun) do
    context = %{coordinator: self(), registry: Process.get(@registry_key)}

    task =
      Task.async(fn ->
        Process.put({ProcessExecution, :cleanup_context}, context)

        try do
          {:ok, fun.()}
        catch
          kind, reason -> {:raised, kind, reason, __STACKTRACE__}
        end
      end)

    Process.put(@worker_key, Map.put(Process.get(@worker_key, %{}), task.ref, task.pid))
    registry = Process.get(@registry_key)
    if :ets.info(registry) != :undefined, do: :ets.insert(registry, {task.ref, task.pid, :worker})
    task
  end

  defp forget_worker(ref) do
    Process.put(@worker_key, Map.delete(Process.get(@worker_key, %{}), ref))
    registry = Process.get(@registry_key)
    if :ets.info(registry) != :undefined, do: :ets.delete(registry, ref)
  end

  # The caller owns this second registry. If the coordinator is killed before
  # its after block can run, no evidence worker outlives Runner's return and the
  # surrounding store lease cannot be released underneath a stale publication.
  defp cancel_registered_workers(registry) do
    workers = for {_ref, pid, :worker} <- :ets.tab2list(registry), do: pid

    monitors =
      Enum.map(workers, fn pid ->
        ref = Process.monitor(pid)
        Process.exit(pid, :kill)
        {ref, pid}
      end)

    wait_monitors(monitors)

    guards =
      for {_ref, pid, {:guard, _owner}} <- :ets.tab2list(registry),
          do: {Process.monitor(pid), pid}

    wait_monitors(guards)
  end

  defp wait_monitors(monitors) do
    Enum.each(monitors, fn {ref, pid} ->
      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      end
    end)
  end

  defp register_guard(guard, worker, token, allow?) do
    ref = Process.monitor(guard)

    Process.put(
      @guard_key,
      Map.put(Process.get(@guard_key, %{}), ref, %{pid: guard, worker: worker})
    )

    reply = if allow? and Process.alive?(worker), do: :ok, else: :cancel
    send(guard, {:blitz_guard_registered, token, reply})
  end

  defp guard_down(ref) do
    {guard, guards} = Map.pop(Process.get(@guard_key, %{}), ref)
    Process.put(@guard_key, guards)
    registry = Process.get(@registry_key)
    if guard && :ets.info(registry) != :undefined, do: :ets.delete(registry, guard.pid)
  end

  defp worker_has_guards?(worker) do
    Enum.any?(Process.get(@guard_key, %{}), fn {_ref, guard} -> guard.worker == worker end)
  end

  defp drain_cleanups(state) do
    Enum.reduce(state.cleanup_replies, state, fn {ref, reply}, acc ->
      if worker_has_guards?(acc.running[ref].pid), do: acc, else: finish_worker(acc, ref, reply)
    end)
  end

  defp await_guards do
    receive do
      {:blitz_guard_register, guard, worker, token} ->
        register_guard(guard, worker, token, false)
        await_guards()

      {:DOWN, ref, :process, _pid, _reason} ->
        guard_down(ref)
        await_guards()
    after
      0 ->
        if map_size(Process.get(@guard_key, %{})) > 0 do
          receive do
            {:DOWN, ref, :process, _pid, _reason} ->
              guard_down(ref)

            {:blitz_guard_register, guard, worker, token} ->
              register_guard(guard, worker, token, false)
          end

          await_guards()
        end
    end
  end

  defp cancel_workers do
    workers = Process.get(@worker_key, %{})

    monitors =
      Enum.map(workers, fn {_task_ref, pid} ->
        ref = Process.monitor(pid)
        Process.unlink(pid)
        Process.exit(pid, :kill)
        {ref, pid}
      end)

    wait_monitors(monitors)
  end

  defp poll(state) do
    receive do
      {:blitz_output_metrics, index, metrics} ->
        state |> cache_output_metrics(index, metrics) |> poll()

      {ref, reply} when is_map_key(state.running, ref) ->
        Process.demonitor(ref, [:flush])
        state |> complete_worker(ref, reply) |> poll()

      {:DOWN, ref, :process, _pid, reason} when is_map_key(state.running, ref) ->
        state |> complete_worker(ref, {:crash, reason}) |> poll()

      {:DOWN, ref, :process, _pid, _reason} when ref == state.monitor ->
        exit(:shutdown)

      {:DOWN, ref, :process, _pid, _reason} ->
        guard_down(ref)
        state |> drain_cleanups() |> poll()

      {:blitz_guard_register, guard, worker, token} ->
        register_guard(guard, worker, token, true)
        poll(state)

      {:cancel, owner} when owner == state.owner ->
        exit(:shutdown)

      {:EXIT, _pid, _reason} ->
        poll(state)
    after
      0 -> state
    end
  end

  defp await(state) do
    time = now(state)

    state = %{
      state
      | memory_wait:
          MemoryWait.update(
            state.memory_wait,
            time,
            state.memory_blocked?,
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

    if state.memory_wait.since do
      event(state, :memory_wait_started, %{retry_at: state.memory_wait.next_at})
    end

    receive do
      {:blitz_output_metrics, index, metrics} ->
        state |> pause_wait() |> cache_output_metrics(index, metrics)

      {ref, reply} when is_map_key(state.running, ref) ->
        Process.demonitor(ref, [:flush])
        complete_worker(pause_wait(state), ref, reply)

      {:DOWN, ref, :process, _pid, reason} when is_map_key(state.running, ref) ->
        complete_worker(pause_wait(state), ref, {:crash, reason})

      {:DOWN, ref, :process, _pid, _reason} when ref == state.monitor ->
        exit(:shutdown)

      {:DOWN, ref, :process, _pid, _reason} ->
        guard_down(ref)
        state |> pause_wait() |> drain_cleanups()

      {:blitz_guard_register, guard, worker, token} ->
        register_guard(guard, worker, token, true)
        pause_wait(state)

      {:cancel, owner} when owner == state.owner ->
        exit(:shutdown)

      {:EXIT, _pid, _reason} ->
        pause_wait(state)

      :blitz_tick ->
        state |> pause_wait() |> retry_due()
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

  defp impossible?(state) do
    state.pending != [] and map_size(state.running) == 0 and state.finalizing == [] and
      not Enum.any?(state.pending, fn item ->
        ready?(item, state) or
          (not is_nil(state.adapter) and prepare_ready?(item, state))
      end)
  end

  defp impossible_failure(state) do
    item = Enum.min_by(state.pending, & &1.index)

    result =
      Result.startup_error(item.command, 0, [], "no ready item: invalid internal dependency plan")

    state |> remove_pending(item) |> finalize(item, result, %{})
  end

  defp dependency_reason(item, state) do
    if item.predecessor && not MapSet.member?(state.success, item.predecessor),
      do: :dependency,
      else: :conflict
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

  defp block(state, item, reason) do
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
          id: item.command.id,
          reason: reason,
          active: map_size(state.running),
          ready: Enum.count(state.pending, &ready?(&1, state)),
          pending: length(state.pending),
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
    if MapSet.member?(state.output_metric_items, index) do
      state
    else
      metrics = Map.get(state.output_metric_data, index, metrics)

      state = %{
        state
        | output_metric_items: MapSet.put(state.output_metric_items, index),
          output_metric_data: Map.delete(state.output_metric_data, index)
      }

      state
      |> update_stats(metrics)
      |> event(:output_metrics, Map.merge(metrics, %{item: index, complete?: complete?}))
    end
  end

  defp cache_output_metrics(state, index, metrics) do
    if MapSet.member?(state.output_metric_items, index),
      do: state,
      else: %{state | output_metric_data: Map.put(state.output_metric_data, index, metrics)}
  end

  defp heartbeat(state) do
    time = now(state)

    if state.options.announce? and time >= state.heartbeat_at do
      IO.puts(
        "Blitz: #{map_size(state.results)}/#{state.total} finished, " <>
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
