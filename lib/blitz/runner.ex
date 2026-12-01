defmodule Blitz.Runner do
  @moduledoc false

  alias Blitz.{Command, Error, OutputBuffer, ProcessExecution, Resources, Result}

  def run(stages, opts), do: run(stages, opts, nil)

  # Impact has two inline callbacks: check ready skips before admission, and
  # wrap actual execution for evidence finalization. Ordinary execution uses
  # neither. No extra jobs, queues, processes, or resource reservations for skips.
  def run(stages, opts, policy) do
    options = options!(opts)
    items = items!(stages)

    outcomes =
      if items == [] do
        %{}
      else
        options =
          if options.timeout == :infinity,
            do: options,
            else: ProcessExecution.execution_options!(options)

        budget = Resources.detect(options.budget)

        owner = self()

        if options.announce? do
          IO.puts(
            "Blitz: #{budget.cpu} CPUs, #{budget.memory_mib || "unknown"} MiB available, #{length(items)} commands"
          )
        end

        Task.async(fn -> schedule(items, budget, options, owner, policy) end)
        |> Task.await(:infinity)
      end

    grouped =
      Enum.map(Enum.with_index(stages), fn {_, stage} ->
        for item <- items,
            item.stage == stage,
            Map.has_key?(outcomes, item.index),
            do: Map.fetch!(outcomes, item.index)
      end)

    results = grouped |> List.flatten() |> Enum.flat_map(&results_for/1)

    if Enum.any?(results, &Result.failed?/1),
      do: {:error, Error.new(results), grouped},
      else: {:ok, grouped}
  end

  @doc false
  def options!(opts) do
    opts =
      Keyword.validate!(opts,
        budget: [],
        timeout: :infinity,
        memory_wait_timeout: 5_000,
        fail_fast?: false,
        announce?: true,
        emit_output?: true,
        prefix_output?: true
      )

    unless opts[:timeout] == :infinity or
             (is_integer(opts[:timeout]) and opts[:timeout] > 0),
           do: raise(ArgumentError, "timeout must be a positive integer or :infinity")

    unless is_integer(opts[:memory_wait_timeout]) and opts[:memory_wait_timeout] >= 0,
      do: raise(ArgumentError, "memory_wait_timeout must be nonnegative")

    Enum.each([:fail_fast?, :announce?, :emit_output?, :prefix_output?], fn key ->
      unless is_boolean(opts[key]), do: raise(ArgumentError, "#{key} must be boolean")
    end)

    _ = Resources.validate_ceilings!(opts[:budget])
    Map.new(opts)
  end

  defp items!(stages) do
    {items, _} =
      stages
      |> Enum.with_index()
      |> Enum.flat_map(fn {%{commands: commands} = stage, number} ->
        unless Map.keys(stage) -- [:commands, :task] == [],
          do: raise(ArgumentError, "stage accepts only :commands and optional :task")

        commands = Enum.map(commands, &Command.new/1)
        ids = Enum.map(commands, & &1.id)
        if ids != Enum.uniq(ids), do: raise(ArgumentError, "duplicate id in stage #{number}")
        Enum.map(commands, &{number, &1})
      end)
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {{stage, command}, index}, previous ->
        demand = command.resources

        {%{
           stage: stage,
           index: index,
           command: command,
           demand: demand,
           predecessor: previous[command.id]
         }, Map.put(previous, command.id, index)}
      end)

    items
  end

  defp schedule(items, budget, options, owner, policy) do
    Process.flag(:trap_exit, true)
    table = :ets.new(__MODULE__, [:set, :public])

    state = %{
      pending: Enum.sort_by(items, &{-&1.demand.priority, &1.index}),
      running: %{},
      results: %{},
      blocked: MapSet.new(),
      interrupted?: false,
      free_cpu: budget.cpu_millis,
      reserved: 0,
      budget: budget,
      options: options,
      table: table,
      owner_ref: Process.monitor(owner),
      owner: owner,
      policy: policy,
      observed?: budget.observed?,
      wait_since: nil,
      started: now(),
      heartbeat: now(),
      total: length(items)
    }

    state |> admit() |> loop()
  end

  defp loop(%{pending: [], running: running} = state) when map_size(running) == 0,
    do: state.results

  defp loop(%{running: running} = state) when map_size(running) > 0 do
    await(heartbeat(state), if(state.pending == [], do: 1_000, else: 250))
  end

  defp loop(state) do
    state = heartbeat(state)
    # With no active workers, at least one remaining item must be ready.
    # An impossible static demand fails immediately; transient pressure gets
    # a bounded wait. A telemetry failure after a good sample never expands admission.
    item = Enum.find(state.pending, &ready?(&1, state))
    ceiling = state.budget.memory_ceiling
    demand = item.demand.memory_mib
    elapsed = if state.wait_since, do: now() - state.wait_since, else: 0

    cond do
      is_integer(ceiling) and demand > ceiling ->
        admission_failure(
          state,
          item,
          "declared memory demand (#{demand} MiB) exceeds budget (#{ceiling} MiB)"
        )

      elapsed >= state.options.memory_wait_timeout ->
        admission_failure(
          state,
          item,
          "insufficient available memory or unavailable telemetry after bounded wait"
        )

      true ->
        await(
          %{state | wait_since: state.wait_since || now()},
          min(250, state.options.memory_wait_timeout - elapsed)
        )
    end
  end

  defp admission_failure(state, item, reason) do
    result = Result.startup_error(item.command, 0, [], reason)
    ProcessExecution.announce_completion(result, state.options)

    state = %{
      state
      | pending: Enum.reject(state.pending, &(&1.index == item.index)),
        wait_since: nil
    }

    state |> complete(item, result) |> admit() |> loop()
  end

  defp admit(%{interrupted?: true} = state), do: %{state | pending: []}

  defp admit(state) do
    if Process.alive?(state.owner), do: admit_pending(state), else: %{state | pending: []}
  end

  defp admit_pending(state) do
    pending =
      if state.options.fail_fast? and MapSet.size(state.blocked) > 0,
        do: [],
        else: Enum.reject(state.pending, &MapSet.member?(state.blocked, &1.command.id))

    state = %{state | pending: pending}

    case {state.policy, pending} do
      {_, []} -> state
      {nil, _} -> admit_if_ready(state)
      {_, _} -> admit_with_policy(state)
    end
  end

  defp admit_with_policy(state) do
    exclusive = Enum.find(state.pending, &exclusive?/1)
    running? = map_size(state.running) > 0

    cond do
      Enum.any?(state.running, fn {_, job} -> exclusive?(job.item) end) -> state
      exclusive && running? -> state
      exclusive -> admit_exclusive(state, exclusive)
      true -> admit_if_ready(state)
    end
  end

  defp exclusive?(item), do: Map.get(item, :exclusive?, false)

  defp admit_if_ready(state) do
    if Enum.any?(state.pending, &ready?(&1, state)),
      do: admit_ready(state, :unobserved),
      else: state
  end

  defp admit_exclusive(state, item) do
    # A deferred item was already ready. No other admission is allowed
    # until it finishes, including while it waits for memory.
    {state, kept, _, skipped?} = admit_item(item, {state, [], :unobserved, false})
    pending = Enum.reject(state.pending, &(&1.index == item.index))
    state = %{state | pending: kept ++ pending}
    if skipped?, do: admit_pending(state), else: state
  end

  defp admit_ready(state, memory) do
    {state, kept, memory, skipped?} =
      Enum.reduce(state.pending, {state, [], memory, false}, &admit_item/2)

    state = %{state | pending: Enum.reverse(kept)}
    # A skip can unlock a predecessor that sorted later by priority.
    if skipped?, do: admit_ready(state, memory), else: state
  end

  defp admit_item(item, {state, kept, memory, skipped?} = acc) do
    if ready?(item, state) and Process.alive?(state.owner) do
      case prepare_ready(item, state) do
        {:skip, _, _} = skip -> {complete(state, item, skip), kept, memory, true}
        {:run, prepared} -> admit_command(item, prepared, acc)
      end
    else
      {state, [item | kept], memory, skipped?}
    end
  end

  defp prepare_ready(item, %{policy: policy}) do
    if policy && not Map.get(item, :checked?, false) do
      case policy.skip.(item.stage, item.command) do
        :run -> {:run, nil}
        other -> other
      end
    else
      {:run, nil}
    end
  end

  defp admit_command(item, prepared, {state, kept, memory, skipped?}) do
    # Skips are decided without sampling headroom or reserving resources.
    {state, memory} = admission_memory(state, memory)
    cpu = min(max(1, ceil(item.demand.cpu * 1000)), state.budget.cpu_millis)
    demand = item.demand.memory_mib
    ceiling = state.budget.memory_ceiling

    fits =
      (is_nil(ceiling) or demand <= ceiling) and
        (memory == :single or (is_integer(memory) and demand <= memory))

    if fits and cpu <= state.free_cpu and Process.alive?(state.owner) do
      {launch(state, item, cpu, prepared), kept,
       if(memory == :single, do: 0, else: memory - demand), skipped?}
    else
      # The observation is deliberately not retained across admission waits.
      # A delayed worker observes again immediately before real work.
      {state, [Map.put(item, :checked?, true) | kept], memory, skipped?}
    end
  end

  defp admission_memory(%{free_cpu: 0} = state, memory), do: {state, memory}

  defp admission_memory(state, :unobserved) do
    headroom = Resources.headroom(state.budget)
    state = %{state | observed?: state.observed? or is_integer(headroom)}

    available =
      Resources.admission_headroom(
        state.budget,
        state.reserved,
        map_size(state.running),
        state.observed?,
        headroom
      )

    {state, available}
  end

  defp admission_memory(state, memory), do: {state, memory}

  defp launch(state, item, cpu, prepared) do
    table = state.table

    options =
      if Map.has_key?(state.options, :group),
        do: state.options,
        else: ProcessExecution.execution_options!(state.options)

    policy = state.policy

    task =
      Task.async(fn ->
        execute = fn ->
          ProcessExecution.execute(item.command, options, table, item.index)
        end

        if policy,
          do:
            policy.run.(
              item.stage,
              item.command,
              prepared,
              execute,
              Map.get(item, :exclusive?, false)
            ),
          else: execute.()
      end)

    job = %{item: item, pid: task.pid, cpu: cpu, started: now()}

    %{
      state
      | running: Map.put(state.running, task.ref, job),
        options: options,
        free_cpu: state.free_cpu - cpu,
        reserved: state.reserved + item.demand.memory_mib,
        wait_since: nil
    }
  end

  defp ready?(%{predecessor: nil}, _), do: true
  defp ready?(item, state), do: Map.has_key?(state.results, item.predecessor)

  defp await(state, delay) do
    receive do
      {ref, result} when is_map_key(state.running, ref) ->
        Process.demonitor(ref, [:flush])
        state |> finish(ref, result) |> admit() |> loop()

      {:DOWN, ref, :process, _, reason} when is_map_key(state.running, ref) ->
        job = Map.fetch!(state.running, ref)

        result =
          Result.worker_crash(
            job.item.command,
            now() - job.started,
            OutputBuffer.tail_from_store(state.table, job.item.index),
            Exception.format_banner(:exit, reason)
          )

        ProcessExecution.announce_completion(result, state.options)
        # A dead worker cannot attest that its external command stopped.
        %{state | interrupted?: true} |> finish(ref, result) |> admit() |> loop()

      {:DOWN, ref, :process, _, _} when ref == state.owner_ref ->
        cancel(state)

      {:EXIT, pid, _} when pid == state.owner ->
        cancel(state)

      {:EXIT, _, _} ->
        await(state, delay)
    after
      delay -> state |> admit() |> loop()
    end
  end

  defp cancel(state) do
    Enum.each(state.running, fn {_, job} -> Process.exit(job.pid, :kill) end)

    Enum.each(state.running, fn {ref, _job} ->
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      end
    end)

    state.results
  end

  defp finish(state, ref, result) do
    {job, running} = Map.pop!(state.running, ref)
    OutputBuffer.clear_store(state.table, job.item.index)

    state = %{
      state
      | running: running,
        free_cpu: state.free_cpu + job.cpu,
        reserved: state.reserved - job.item.demand.memory_mib
    }

    if result == :exclusive do
      # The policy declined to launch the external command. Release the
      # reservation, keep its predecessor relation unresolved, and retry
      # with a fresh observation after all active workers have drained.
      item = Map.merge(job.item, %{exclusive?: true, checked?: true})

      pending =
        Enum.sort_by([item | state.pending], &pending_order/1)

      %{state | pending: pending}
    else
      complete(state, job.item, result)
    end
  end

  defp pending_order(%{exclusive?: true, index: index}), do: {0, index, index}
  defp pending_order(item), do: {1, -item.demand.priority, item.index}

  defp complete(state, item, result) do
    failed? = Enum.any?(results_for(result), &Result.failed?/1)
    blocked = if failed?, do: MapSet.put(state.blocked, item.command.id), else: state.blocked
    %{state | results: Map.put(state.results, item.index, result), blocked: blocked}
  end

  defp results_for(%Result{} = result), do: [result]
  defp results_for({:executed, %Result{} = result, _}), do: [result]
  defp results_for(_), do: []

  defp heartbeat(%{options: %{announce?: false}} = state), do: state

  defp heartbeat(state) do
    time = now()

    if time - state.heartbeat >= 10_000 do
      IO.puts(
        "Blitz: #{map_size(state.results)}/#{state.total} finished, " <>
          "#{map_size(state.running)} active, #{length(state.pending)} queued, " <>
          "#{div(time - state.started, 1_000)}s elapsed"
      )

      %{state | heartbeat: time}
    else
      state
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
