defmodule Blitz.ProcessExecution do
  @moduledoc false

  alias Blitz.{Command, OutputBuffer, Result}

  # Resolve once per run. A native process-group wrapper is required rather
  # than silently offering an unowned subprocess on unsupported platforms.
  def group_tools do
    timeout =
      System.find_executable(if(:os.type() == {:unix, :darwin}, do: "gtimeout", else: "timeout"))

    kill = System.find_executable("kill")

    if timeout && kill && match?({:unix, _}, :os.type()) do
      case System.cmd(timeout, ["--kill-after=1s", "0", "true"], stderr_to_stdout: true) do
        {_, 0} -> {timeout, kill}
        _ -> nil
      end
    end
  rescue
    ErlangError -> nil
  end

  def resolve_executable(executable, command) do
    cwd = command.cd || File.cwd!()

    if String.contains?(executable, "/") do
      executable_path(Path.expand(executable, cwd))
    else
      path =
        case List.keyfind(command.env, "PATH", 0) do
          {"PATH", value} -> value
          nil -> System.get_env("PATH")
        end

      if path do
        path
        |> String.split(":")
        |> Enum.find_value(fn dir ->
          executable_path(
            Path.expand(Path.join(if(dir == "", do: ".", else: dir), executable), cwd)
          )
        end)
      end
    end
  end

  defp executable_path(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} ->
        if Bitwise.band(mode, 0o111) != 0, do: path

      _ ->
        nil
    end
  end

  def execute(command, options, table, index, coordinator, invocation_owner) do
    started = now()

    if options.announce?,
      do: IO.puts("==> #{command.id}: #{Enum.join([command.command | command.args], " ")}")

    result =
      try do
        case Command.missing_requirements(command) do
          [] ->
            run_port(command, options, table, index, coordinator, invocation_owner, started)

          missing ->
            Result.startup_error(
              command,
              now() - started,
              [],
              "missing required paths: #{inspect(missing)}"
            )
        end
      rescue
        error ->
          Result.startup_error(
            command,
            now() - started,
            OutputBuffer.tail_from_store(table, index),
            Exception.format_banner(:error, error)
          )
      end

    announce_completion(result, options)
    result
  end

  defp run_port(command, options, table, index, coordinator, invocation_owner, started) do
    unless options.group,
      do: raise(ArgumentError, "Blitz requires GNU timeout and kill (gtimeout on macOS)")

    executable =
      resolve_executable(command.command, command) ||
        raise(ArgumentError, "executable unavailable: #{command.command}")

    buffer =
      OutputBuffer.new(command.id,
        emit_output?: options.emit_output?,
        prefix_output?: options.prefix_output?,
        output_path: command.output_path,
        tail_store: table,
        tail_store_key: index
      )

    owner = self()

    {guard, ref} =
      spawn_monitor(fn ->
        guard_start(owner, coordinator, invocation_owner, executable, command, options)
      end)

    try do
      # Register before the guard may open a port. A killed worker cannot
      # leave an unregistered OS group behind; the guard monitors both owners.
      true = :ets.insert(table, {{:guard, index}, guard})
      send(guard, :start)
      {outcome, buffer} = collect(guard, ref, buffer)
      tail = buffer |> OutputBuffer.flush() |> OutputBuffer.tail()
      duration = now() - started

      case outcome do
        {:exit, code} -> Result.from_command(command, code, duration, tail)
        :timeout -> Result.timeout(command, duration, tail, options.timeout)
        {:startup_error, reason} -> Result.startup_error(command, duration, tail, reason)
        {:worker_crash, reason} -> Result.worker_crash(command, duration, tail, reason)
      end
    after
      send(guard, :cancel)

      if Process.alive?(guard) do
        receive do
          {:DOWN, ^ref, :process, ^guard, _} -> :ok
        end
      else
        Process.demonitor(ref, [:flush])
      end

      OutputBuffer.close(buffer)
    end
  end

  defp collect(guard, ref, buffer) do
    receive do
      {^guard, {:data, bytes}} ->
        buffer = OutputBuffer.emit(buffer, bytes)
        send(guard, :ack)
        collect(guard, ref, buffer)

      {^guard, {:terminal, outcome}} ->
        {outcome, buffer}

      {:DOWN, ^ref, :process, ^guard, reason} ->
        {{:worker_crash, "command guardian exited: #{inspect(reason)}"}, buffer}
    end
  end

  defp guard_start(owner, coordinator, invocation_owner, executable, command, options) do
    owner_ref = Process.monitor(owner)
    coordinator_ref = Process.monitor(coordinator)
    invocation_ref = Process.monitor(invocation_owner)
    Process.flag(:trap_exit, true)

    receive do
      :start ->
        if Process.alive?(owner) and Process.alive?(coordinator) and
             Process.alive?(invocation_owner) do
          guarded_port(
            owner,
            [owner_ref, coordinator_ref, invocation_ref],
            executable,
            command,
            options
          )
        end

      :cancel ->
        :ok

      {:DOWN, ref, :process, _, _} when ref in [owner_ref, coordinator_ref, invocation_ref] ->
        :ok
    end
  end

  defp guarded_port(owner, refs, executable, command, options) do
    {timeout, kill} = options.group
    args = ["--kill-after=1s", watchdog_seconds(options.timeout), executable | command.args]
    deadline = if options.timeout == :infinity, do: :infinity, else: now() + options.timeout

    case open_port(timeout, port_options(command, args)) do
      {:ok, port} ->
        pid =
          case Port.info(port, :os_pid) do
            {:os_pid, pid} -> pid
            nil -> nil
          end

        # The guard remains the port owner for the entire command. It forwards
        # at most one unacknowledged chunk, and can enforce the deadline even
        # while the output consumer is blocked on its IO leader.
        state = %{
          port: port,
          pid: pid,
          kill: kill,
          owner: owner,
          refs: refs,
          deadline: deadline,
          waiting?: false,
          terminal: nil
        }

        try do
          guard_loop(state)
        catch
          kind, reason ->
            cleanup(state, false)

            send(
              owner,
              {self(), {:terminal, {:worker_crash, Exception.format_banner(kind, reason)}}}
            )
        end

      {:error, reason} ->
        send(owner, {self(), {:terminal, {:startup_error, reason}}})
    end
  end

  defp open_port(executable, opts) do
    {:ok, Port.open({:spawn_executable, executable}, opts)}
  rescue
    error -> {:error, Exception.format_banner(:error, error)}
  end

  defp guard_loop(%{terminal: outcome, waiting?: false} = state) when not is_nil(outcome) do
    # Port data precedes its exit status. If the exit was received while an
    # acknowledgement was outstanding, drain those already queued chunks.
    port = state.port

    receive do
      {^port, {:data, bytes}} -> forward(state, bytes)
    after
      0 -> send(state.owner, {self(), {:terminal, outcome}})
    end
  end

  defp guard_loop(state) do
    %{port: port, refs: refs, waiting?: waiting, terminal: terminal} = state

    remaining =
      if state.deadline == :infinity, do: :infinity, else: max(0, state.deadline - now())

    if remaining == 0 and is_nil(terminal) do
      finish_port(state, :timeout, false)
    else
      receive do
        {^port, {:data, bytes}} when not waiting ->
          forward(state, bytes)

        :ack when waiting ->
          guard_loop(%{state | waiting?: false})

        {^port, {:exit_status, code}} when is_nil(terminal) ->
          finish_port(state, {:exit, code}, true)

        {:EXIT, ^port, :normal} ->
          guard_loop(state)

        {:EXIT, ^port, reason} when is_nil(terminal) ->
          finish_port(state, {:worker_crash, "port exited: #{inspect(reason)}"}, false)

        :cancel ->
          if is_nil(terminal), do: cleanup(state, false)

        {:DOWN, ref, :process, _, _} ->
          if ref in refs do
            if is_nil(terminal), do: cleanup(state, false)
          else
            guard_loop(state)
          end
      after
        remaining -> finish_port(state, :timeout, false)
      end
    end
  end

  defp forward(state, bytes) do
    send(state.owner, {self(), {:data, bytes}})
    guard_loop(%{state | waiting?: true})
  end

  defp finish_port(state, outcome, exited?) do
    cleanup(state, exited?)
    guard_loop(%{state | terminal: outcome, deadline: :infinity})
  end

  defp cleanup(%{port: port, pid: pid, kill: kill}, exited?) do
    if is_integer(pid) do
      # Even on normal exit a command may have left background descendants.
      # On cancellation also cover the small interval before timeout sets pgid.
      case System.cmd(kill, ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true) do
        {_, 0} ->
          :ok

        _ when not exited? ->
          System.cmd(kill, ["-KILL", "--", "#{pid}"], stderr_to_stdout: true)
          System.cmd(kill, ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true)

        _ ->
          :ok
      end
    end

    if not exited? and Port.info(port) do
      receive do
        {^port, {:exit_status, _}} -> :ok
        {:EXIT, ^port, _} -> :ok
      after
        1_000 -> :ok
      end

      if Port.info(port), do: Port.close(port)
    end

    :ok
  rescue
    error in ArgumentError -> if Port.info(port), do: reraise(error, __STACKTRACE__), else: :ok
  end

  defp port_options(command, args) do
    env =
      Enum.map(command.env, fn {key, value} ->
        {to_charlist(key), if(is_nil(value), do: false, else: to_charlist(value))}
      end)

    opts = [:binary, :exit_status, :stderr_to_stdout, :use_stdio, {:args, args}, {:env, env}]
    if command.cd, do: [{:cd, command.cd} | opts], else: opts
  end

  defp watchdog_seconds(:infinity), do: "0"
  defp watchdog_seconds(ms), do: "#{div(ms + 999, 1000) + 2}s"

  def announce_completion(_, %{announce?: false}), do: :ok

  def announce_completion(result, _) do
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
