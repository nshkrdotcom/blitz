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
        budget = Resources.detect(options.budget)

        group =
          if policy do
            :unresolved
          else
            ProcessExecution.group_tools() ||
              raise(ArgumentError, "Blitz requires GNU timeout and kill (gtimeout on macOS)")
          end

        options = Map.put(options, :group, group)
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

    results = for %Result{} = result <- List.flatten(grouped), do: result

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

    unless opts[:timeout] == :infinity or (is_integer(opts[:timeout]) and opts[:timeout] > 0),
      do: raise(ArgumentError, "timeout must be positive or :infinity")

    unless is_integer(opts[:memory_wait_timeout]) and opts[:memory_wait_timeout] >= 0,
      do: raise(ArgumentError, "memory_wait_timeout must be nonnegative")

    Enum.each([:fail_fast?, :announce?, :emit_output?, :prefix_output?], fn key ->
      unless is_boolean(opts[key]), do: raise(ArgumentError, "#{key} must be boolean")
    end)

    _ = Resources.validate_ceilings!(opts[:budget])
    Map.new(opts)
  end

  def group_tools_available?, do: not is_nil(ProcessExecution.group_tools())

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
        demand = Command.demand!(command.command, command.args, command.resources)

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
      free_cpu: budget.cpu_millis,
      reserved: 0,
      budget: budget,
      options: options,
      table: table,
      owner_ref: Process.monitor(owner),
      owner: owner,
      policy: policy,
      observed?: budget.observed?,
      wait_since: nil
    }

    state |> admit() |> loop()
  end

  defp loop(%{pending: [], running: running} = state) when map_size(running) == 0,
    do: state.results

  defp loop(%{running: running} = state) when map_size(running) > 0, do: await(state, 250)

  defp loop(state) do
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

  defp admit(state) do
    pending =
      if state.options.fail_fast? and MapSet.size(state.blocked) > 0,
        do: [],
        else: Enum.reject(state.pending, &MapSet.member?(state.blocked, &1.command.id))

    state = settle_skips(%{state | pending: pending})

    if state.pending == [] or state.free_cpu == 0 or
         not Enum.any?(state.pending, &ready?(&1, state)) do
      state
    else
      headroom = Resources.headroom(state.budget)
      state = %{state | observed?: state.observed? or not is_nil(headroom)}
      # Deliberately conservative: live headroom and full outstanding peaks
      # both constrain admission; no optimistic credit for measured child RSS.
      available =
        Resources.admission_headroom(
          state.budget,
          state.reserved,
          map_size(state.running),
          state.observed?,
          headroom
        )

      {state, kept, _} = Enum.reduce(state.pending, {state, [], available}, &admit_item/2)
      %{state | pending: Enum.reverse(kept)}
    end
  end

  defp settle_skips(%{policy: nil} = state), do: state

  defp settle_skips(state) do
    {state, kept, skipped?} =
      Enum.reduce(state.pending, {state, [], false}, fn item, {state, kept, skipped?} ->
        if not Map.get(item, :checked?, false) and ready?(item, state) do
          case state.policy.skip.(item.stage, item.command) do
            :run -> {state, [Map.put(item, :checked?, true) | kept], skipped?}
            {:skip, _, _} = skip -> {complete(state, item, skip), kept, true}
          end
        else
          {state, [item | kept], skipped?}
        end
      end)

    state = %{state | pending: Enum.reverse(kept)}
    # A skipped predecessor may unlock an earlier entry in priority order.
    if skipped?, do: settle_skips(state), else: state
  end

  defp admit_item(item, {state, kept, memory}) do
    cpu = min(max(1, ceil(item.demand.cpu * 1000)), state.budget.cpu_millis)
    demand = item.demand.memory_mib
    ceiling = state.budget.memory_ceiling

    fits =
      (is_nil(ceiling) or demand <= ceiling) and
        (memory == :single or (is_integer(memory) and demand <= memory))

    if fits and cpu <= state.free_cpu and ready?(item, state) do
      {launch(state, item, cpu), kept, if(memory == :single, do: 0, else: memory - demand)}
    else
      {state, [item | kept], memory}
    end
  end

  defp launch(state, item, cpu) do
    coordinator = self()

    options =
      if state.options.group == :unresolved,
        do: %{state.options | group: ProcessExecution.group_tools()},
        else: state.options

    table = state.table
    policy = state.policy
    owner = state.owner

    task =
      Task.async(fn ->
        execute = fn ->
          ProcessExecution.execute(item.command, options, table, item.index, coordinator, owner)
        end

        if policy, do: policy.run.(item.stage, item.command, execute), else: execute.()
      end)

    job = %{item: item, pid: task.pid, cpu: cpu, started: now()}

    %{
      state
      | options: options,
        running: Map.put(state.running, task.ref, job),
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
        await_guard(state.table, job.item.index)

        result =
          Result.worker_crash(
            job.item.command,
            now() - job.started,
            OutputBuffer.tail_from_store(state.table, job.item.index),
            Exception.format_banner(:exit, reason)
          )

        ProcessExecution.announce_completion(result, state.options)
        state |> finish(ref, result) |> admit() |> loop()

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

    Enum.each(state.running, fn {ref, job} ->
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      end

      await_guard(state.table, job.item.index)
    end)

    exit(:shutdown)
  end

  defp await_guard(table, index) do
    case :ets.lookup(table, {:guard, index}) do
      [{_, guard}] ->
        ref = Process.monitor(guard)
        send(guard, :cancel)

        receive do
          {:DOWN, ^ref, :process, ^guard, _} -> :ok
        end

      [] ->
        :ok
    end
  end

  defp finish(state, ref, result) do
    {job, running} = Map.pop!(state.running, ref)
    OutputBuffer.clear_store(state.table, job.item.index)
    :ets.delete(state.table, {:guard, job.item.index})

    state = %{
      state
      | running: running,
        free_cpu: state.free_cpu + job.cpu,
        reserved: state.reserved - job.item.demand.memory_mib
    }

    complete(state, job.item, result)
  end

  defp complete(state, item, result) do
    failed? = match?(%Result{}, result) and Result.failed?(result)
    blocked = if failed?, do: MapSet.put(state.blocked, item.command.id), else: state.blocked
    %{state | results: Map.put(state.results, item.index, result), blocked: blocked}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
