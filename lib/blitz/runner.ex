defmodule Blitz.Runner do
  @moduledoc false

  alias Blitz.{Command, Error, OutputBuffer, Resources, Result}

  @memory_retry_ms 5_000

  @spec run([Blitz.stage()], [Blitz.option()]) ::
          {:ok, [[Result.t()]]} | {:error, Error.t(), [[Result.t()]]}
  def run(stages, opts) do
    options = options!(opts)
    items = items!(stages)
    budget = Resources.detect(options.budget)
    owner = self()

    if options.announce? do
      IO.puts(
        "Blitz: #{budget.cpu} CPUs, #{budget.memory_mib || "unknown"} MiB available, " <>
          "#{length(items)} commands; admission=advisory"
      )
    end

    results =
      Task.async(fn -> schedule(items, budget, options, owner) end) |> Task.await(:infinity)

    grouped =
      Enum.map(Enum.with_index(stages), fn {_stage, stage_index} ->
        for item <- items, item.stage == stage_index, result = results[item.index], do: result
      end)

    if Enum.any?(List.flatten(grouped), &Result.failed?/1),
      do: {:error, Error.new(List.flatten(grouped)), grouped},
      else: {:ok, grouped}
  end

  defp options!(opts) do
    opts =
      Keyword.validate!(opts,
        budget: [],
        timeout: :infinity,
        fail_fast?: false,
        announce?: true,
        emit_output?: true,
        prefix_output?: true
      )

    timeout = opts[:timeout]
    validate_timeout!(timeout)

    Enum.each([:fail_fast?, :announce?, :emit_output?, :prefix_output?], fn key ->
      unless is_boolean(opts[key]), do: raise(ArgumentError, "#{key} must be boolean")
    end)

    group = group_tools()

    if timeout != :infinity and is_nil(group),
      do: raise(ArgumentError, "finite timeout requires GNU timeout and kill (gtimeout on macOS)")

    Map.new(opts) |> Map.put(:group, group)
  end

  defp validate_timeout!(:infinity), do: :ok
  defp validate_timeout!(timeout) when is_integer(timeout) and timeout > 0, do: :ok

  defp validate_timeout!(_),
    do: raise(ArgumentError, "timeout must be a positive integer or :infinity")

  @doc false
  def group_tools_available?, do: not is_nil(group_tools())

  defp group_tools do
    group_tool =
      if :os.type() == {:unix, :darwin},
        do: System.find_executable("gtimeout"),
        else: System.find_executable("timeout")

    kill = System.find_executable("kill")

    if group_tool && kill && match?({:unix, _}, :os.type()) && gnu_timeout?(group_tool),
      do: {group_tool, kill}
  end

  defp gnu_timeout?(executable) do
    match?(
      {_, 0},
      System.cmd(executable, ["--kill-after=1s", "0", "true"], stderr_to_stdout: true)
    )
  rescue
    ErlangError -> false
  end

  defp items!(stages) do
    {items, _previous} =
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
        {%{stage: stage, index: index, command: command, predecessor: previous[command.id]},
         Map.put(previous, command.id, index)}
      end)

    items
  end

  defp schedule(items, budget, options, owner) do
    Process.flag(:trap_exit, true)
    monitor = Process.monitor(owner)
    tail_store = :ets.new(__MODULE__, [:set, :public])
    started = now()

    state = %{
      pending: Enum.sort_by(items, &{-&1.command.resources.priority, &1.index}),
      running: %{},
      results: %{},
      blocked: MapSet.new(),
      free_cpu: budget.cpu,
      reserved: 0,
      budget: budget,
      options: options,
      tail_store: tail_store,
      monitor: monitor,
      started: started,
      heartbeat: started,
      memory_wait_at: nil,
      total: length(items)
    }

    state |> admit() |> loop()
  end

  defp loop(state) do
    state = heartbeat(state)

    cond do
      map_size(state.running) > 0 ->
        await(state)

      state.pending == [] ->
        state.results

      true ->
        # No running command can free capacity. Report a real admission failure
        # rather than silently waiting forever or exceeding the detected budget.
        [item | _] = Enum.filter(state.pending, &ready?(&1, state))

        reason =
          admission_failure_reason(item.command.resources.memory_mib, state.budget.memory_mib)

        result = Result.startup_error(item.command, 0, [], reason)
        announce_completion(result, state.options)
        state |> complete(item, result) |> admit() |> loop()
    end
  end

  defp admission_failure_reason(demand_mib, budget_mib)
       when is_integer(budget_mib) and demand_mib > budget_mib do
    "declared memory demand (#{demand_mib} MiB) exceeds budget (#{budget_mib} MiB)"
  end

  defp admission_failure_reason(_demand_mib, _budget_mib) do
    "insufficient available memory for declared demand"
  end

  defp admit(%{pending: []} = state), do: %{state | memory_wait_at: nil}

  defp admit(state) do
    pending = Enum.reject(state.pending, &MapSet.member?(state.blocked, &1.command.id))

    pending =
      if state.options.fail_fast? and MapSet.size(state.blocked) > 0, do: [], else: pending

    admit_ready(%{state | pending: pending, memory_wait_at: nil})
  end

  defp admit_ready(%{pending: []} = state), do: state
  defp admit_ready(%{free_cpu: 0} = state), do: state

  defp admit_ready(state) do
    headroom = Resources.headroom(state.budget)

    available =
      if state.budget.memory_mib,
        do:
          min(
            max(state.budget.memory_mib - state.reserved, 0),
            headroom || state.budget.memory_mib
          ),
        else: nil

    {state, kept, _available, memory_blocked?} =
      Enum.reduce(state.pending, {state, [], available, false}, &admit_item/2)

    wait_at = if memory_blocked? and map_size(state.running) > 0, do: now(), else: nil
    %{state | pending: Enum.reverse(kept), memory_wait_at: wait_at}
  end

  defp admit_item(item, {state, kept, memory, memory_blocked?}) do
    demand = item.command.resources
    cpu = min(demand.cpu, state.budget.cpu)
    ready_now? = ready?(item, state)
    cpu_ok? = cpu <= state.free_cpu

    memory_ok? =
      if is_nil(memory), do: map_size(state.running) == 0, else: demand.memory_mib <= memory

    if ready_now? and cpu_ok? and memory_ok? do
      {launch(state, item, cpu), kept, if(memory, do: memory - demand.memory_mib, else: nil),
       memory_blocked?}
    else
      blocked_by_mem? = memory_blocked? or (ready_now? and cpu_ok? and not memory_ok?)
      {state, [item | kept], memory, blocked_by_mem?}
    end
  end

  defp launch(state, item, cpu) do
    options = state.options
    store = state.tail_store
    task = Task.async(fn -> execute(item.command, item.index, options, store) end)
    memory = item.command.resources.memory_mib
    job = %{item: item, cpu: cpu, memory: memory, started: now()}

    %{
      state
      | running: Map.put(state.running, task.ref, job),
        free_cpu: state.free_cpu - cpu,
        reserved: state.reserved + memory
    }
  end

  defp ready?(%{predecessor: nil}, _state), do: true
  defp ready?(item, state), do: Map.has_key?(state.results, item.predecessor)

  defp await(state) do
    receive do
      {ref, result} when is_map_key(state.running, ref) ->
        Process.demonitor(ref, [:flush])
        state |> finish(ref, result) |> admit() |> loop()

      {:DOWN, ref, :process, _pid, reason} when is_map_key(state.running, ref) ->
        job = Map.fetch!(state.running, ref)

        result =
          Result.worker_crash(
            job.item.command,
            now() - job.started,
            OutputBuffer.tail_from_store(state.tail_store, job.item.index),
            Exception.format_banner(:exit, reason)
          )

        announce_completion(result, state.options)
        state |> finish(ref, result) |> admit() |> loop()

      {:DOWN, ref, :process, _pid, _reason} when ref == state.monitor ->
        exit(:shutdown)

      {:EXIT, _pid, _reason} ->
        await(state)
    after
      1_000 ->
        state |> maybe_retry_memory_admission() |> loop()
    end
  end

  defp maybe_retry_memory_admission(%{memory_wait_at: nil} = state), do: state

  defp maybe_retry_memory_admission(%{memory_wait_at: wait_at} = state) do
    if now() - wait_at >= @memory_retry_ms, do: admit(state), else: state
  end

  defp finish(state, ref, result) do
    {job, running} = Map.pop!(state.running, ref)

    state = %{
      state
      | running: running,
        free_cpu: state.free_cpu + job.cpu,
        reserved: state.reserved - job.memory
    }

    complete(state, job.item, result)
  end

  defp complete(state, item, result) do
    blocked =
      if Result.failed?(result),
        do: MapSet.put(state.blocked, item.command.id),
        else: state.blocked

    %{state | results: Map.put(state.results, item.index, result), blocked: blocked}
  end

  defp heartbeat(state) do
    time = now()

    if state.options.announce? and time - state.heartbeat >= 10_000 do
      skipped =
        max(
          state.total - map_size(state.results) - map_size(state.running) - length(state.pending),
          0
        )

      skipped_suffix = if skipped > 0, do: ", #{skipped} skipped", else: ""

      IO.puts(
        "Blitz: #{map_size(state.results)}/#{state.total} finished, " <>
          "#{map_size(state.running)} active, #{length(state.pending)} queued#{skipped_suffix}, " <>
          "#{div(time - state.started, 1_000)}s elapsed"
      )

      %{state | heartbeat: time}
    else
      state
    end
  end

  defp execute(command, index, options, store) do
    if options.announce?,
      do: IO.puts("==> #{command.id}: #{Enum.join([command.command | command.args], " ")}")

    started = now()

    result =
      try do
        buffer =
          OutputBuffer.new(command.id,
            emit_output?: options.emit_output?,
            output_path: command.output_path,
            prefix_output?: options.prefix_output?,
            tail_store: store,
            tail_store_key: index
          )

        try do
          {outcome, buffer} = collect_command(command, options, buffer)
          tail = buffer |> OutputBuffer.flush() |> OutputBuffer.tail()

          case outcome do
            :timeout -> Result.timeout(command, now() - started, tail, options.timeout)
            code -> Result.from_command(command, code, now() - started, tail)
          end
        after
          OutputBuffer.close(buffer)
        end
      rescue
        error ->
          Result.startup_error(
            command,
            now() - started,
            OutputBuffer.tail_from_store(store, index),
            Exception.format_banner(:error, error)
          )
      end

    announce_completion(result, options)
    result
  end

  defp collect_command(command, options, buffer) do
    {executable, args} = invocation(command, options)

    executable =
      System.find_executable(executable) ||
        raise(ArgumentError, "executable unavailable: #{executable}")

    {executable, args} = with_watchdog({executable, args}, options)

    port = Port.open({:spawn_executable, executable}, port_options(command, args))
    guard = guard_owner(port, options.group)
    deadline = if options.timeout == :infinity, do: :infinity, else: now() + options.timeout

    try do
      collect(port, buffer, deadline, options.group)
    after
      if Port.info(port), do: terminate(port, options.group)
      if guard, do: send(guard, :finished)
    end
  end

  defp with_watchdog(invocation, %{group: nil}), do: invocation

  defp with_watchdog({executable, args}, %{group: {timeout, _kill}, timeout: duration}),
    do: {timeout, ["--kill-after=1s", watchdog_seconds(duration), executable | args]}

  defp port_options(command, args) do
    env =
      Enum.map(command.env, fn {key, value} ->
        {to_charlist(key), if(value, do: to_charlist(value), else: false)}
      end)

    options = [:binary, :exit_status, :stderr_to_stdout, :use_stdio, {:args, args}, {:env, env}]
    if command.cd, do: [{:cd, command.cd} | options], else: options
  end

  defp collect(port, buffer, deadline, group) do
    remaining = if deadline == :infinity, do: :infinity, else: max(deadline - now(), 0)

    if remaining == 0 do
      terminate(port, group)
      {:timeout, buffer}
    else
      receive do
        {^port, {:data, data}} -> collect(port, OutputBuffer.emit(buffer, data), deadline, group)
        {^port, {:exit_status, code}} -> {code, buffer}
      after
        remaining ->
          terminate(port, group)
          {:timeout, buffer}
      end
    end
  end

  defp watchdog_seconds(:infinity), do: "0"
  defp watchdog_seconds(milliseconds), do: "#{div(milliseconds + 999, 1000) + 2}s"

  defp invocation(%Command{command: "mix", args: args}, %{emit_output?: true}) do
    if IO.ANSI.enabled?() and "--no-color" not in args and
         not is_nil(System.find_executable("mix")) and
         not is_nil(System.find_executable("elixir")) do
      {"elixir", ["--erl", "-elixir ansi_enabled true", "-e", "Mix.CLI.main()", "--" | args]}
    else
      {"mix", args}
    end
  end

  defp invocation(command, _options), do: {command.command, command.args}

  defp guard_owner(_port, nil), do: nil

  defp guard_owner(port, {_timeout, kill}) do
    case Port.info(port, :os_pid) do
      {:os_pid, pid} ->
        owner = self()

        spawn(fn ->
          ref = Process.monitor(owner)

          receive do
            :finished -> Process.demonitor(ref, [:flush])
            {:DOWN, ^ref, :process, ^owner, _reason} -> kill_group(kill, pid)
          end
        end)

      nil ->
        nil
    end
  end

  defp terminate(port, group) do
    case {group, Port.info(port, :os_pid)} do
      {{_timeout, kill}, {:os_pid, pid}} -> kill_group(kill, pid)
      _ -> :ok
    end

    if Port.info(port), do: Port.close(port)
    :ok
  rescue
    error in ArgumentError ->
      if Port.info(port), do: reraise(error, __STACKTRACE__), else: :ok
  end

  defp kill_group(kill, pid) do
    case System.cmd(kill, ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      _ ->
        _ = System.cmd(kill, ["-KILL", "--", "#{pid}"], stderr_to_stdout: true)
        _ = System.cmd(kill, ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true)
        :ok
    end
  end

  defp announce_completion(_result, %{announce?: false}), do: :ok

  defp announce_completion(result, _options) do
    status =
      case result.failure_kind do
        nil -> "ok"
        :exit -> "failed (#{result.exit_code})"
        other -> to_string(other)
      end

    IO.puts("<== #{result.id}: #{status} in #{result.duration_ms}ms")
  end

  defp now, do: System.monotonic_time(:millisecond)
end
