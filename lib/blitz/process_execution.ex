defmodule Blitz.ProcessExecution do
  @moduledoc false

  alias Blitz.{Command, OutputBuffer, Result}

  @termination_grace_seconds 1
  @escalation_delay @termination_grace_seconds * 1_000 + 1

  def resolve_executable(executable, command) do
    cwd = command.cd || File.cwd!()

    if String.contains?(executable, "/") do
      executable_path(Path.absname(executable, cwd))
    else
      resolve_on_path(executable, child_path(command), cwd)
    end
  end

  defp child_path(command) do
    case List.keyfind(command.env, "PATH", 0) do
      {"PATH", value} -> value
      nil -> System.get_env("PATH")
    end
  end

  defp resolve_on_path(_executable, nil, _cwd), do: nil

  defp resolve_on_path(executable, path, cwd) do
    path
    |> String.split(":")
    |> Enum.find_value(fn directory ->
      executable_path(Path.absname(Path.join(directory, executable), cwd))
    end)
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
            run_command(command, options, table, index, coordinator, invocation_owner, started)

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

  defp run_command(command, options, table, index, coordinator, invocation_owner, started) do
    if command.cd && not File.dir?(command.cd),
      do: raise(ArgumentError, "working directory unavailable: #{command.cd}")

    validate_native_arguments!(command)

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
        launch_when_registered(owner, coordinator, invocation_owner, executable, command, options)
      end)

    try do
      # Register before launch so the scheduler can await native termination
      # even if the output worker dies during the launch call.
      true = :ets.insert(table, {{:guard, index}, guard})
      send(guard, :start)
      {outcome, buffer} = collect(guard, ref, buffer)
      tail = buffer |> OutputBuffer.flush() |> OutputBuffer.tail()
      result(outcome, command, now() - started, tail, options.timeout)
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

  defp validate_native_arguments!(command) do
    if Enum.any?(command.args, &contains_nul?/1),
      do: raise(ArgumentError, "command arguments must not contain null bytes")

    if Enum.any?(command.env, fn {key, value} ->
         key == "" or :binary.match(key, ["=", <<0>>]) != :nomatch or
           (value != nil and contains_nul?(value))
       end),
       do: raise(ArgumentError, "invalid command environment entry")
  end

  defp contains_nul?(value), do: :binary.match(value, <<0>>) != :nomatch

  defp result(outcome, command, duration, tail, timeout) do
    case outcome do
      {:exit, code} -> Result.from_command(command, code, duration, tail)
      {:signal, signal, core?} -> Result.signal(command, duration, tail, signal, core?)
      :timeout -> Result.timeout(command, duration, tail, timeout)
      {:startup_error, reason} -> Result.startup_error(command, duration, tail, reason)
      {:worker_crash, reason} -> Result.worker_crash(command, duration, tail, reason)
    end
  end

  defp collect(guard, ref, buffer) do
    receive do
      {^guard, {:data, bytes}} ->
        buffer = OutputBuffer.emit(buffer, bytes)
        collect(guard, ref, buffer)

      {^guard, {:terminal, outcome}} ->
        {outcome, buffer}

      {:DOWN, ^ref, :process, ^guard, reason} ->
        {{:worker_crash, "command guardian exited: #{inspect(reason)}"}, buffer}
    end
  end

  defp launch_when_registered(owner, coordinator, invocation_owner, executable, command, options) do
    Process.flag(:trap_exit, true)
    owners = [owner, coordinator, invocation_owner]
    Enum.each(owners, &Process.monitor/1)

    receive do
      :start ->
        if Enum.all?(owners, &Process.alive?/1),
          do: run_linked(owner, executable, command, options.timeout)

      :cancel ->
        :ok

      {:DOWN, _, :process, _, _} ->
        :ok
    end
  end

  defp run_linked(owner, executable, command, timeout) do
    case launch(executable, command) do
      {:ok, managed, os_pid} ->
        deadline = if timeout == :infinity, do: :infinity, else: now() + timeout
        relay(owner, managed, os_pid, deadline, nil)

      {:error, reason} ->
        send(owner, {self(), {:terminal, {:startup_error, inspect(reason)}}})
    end
  end

  defp launch(executable, command) do
    # Mix tasks can run without starting their project application.
    with {:ok, _} <- Application.ensure_all_started(:erlexec) do
      env =
        Map.merge(
          System.get_env(),
          Map.new(command.env, fn {key, value} ->
            {key, value || false}
          end)
        )

      options = [
        :stdout,
        {:stderr, :stdout},
        {:group, 0},
        :kill_group,
        {:kill_timeout, @termination_grace_seconds},
        {:env, [:clear | Map.to_list(env)]},
        {:cd, Path.absname(command.cd || File.cwd!())}
      ]

      :exec.run_link([executable | command.args], options)
    end
  catch
    :exit, reason -> {:error, reason}
  end

  # Keep lifecycle messages independent of the worker's synchronous output.
  # erlexec sends data and the linked exit from the same managed Erlang process.
  defp relay(owner, managed, os_pid, deadline, timed_out) do
    remaining = if deadline == :infinity, do: :infinity, else: max(0, deadline - now())

    if remaining == 0 do
      case :exec.stop(managed) do
        :ok when is_nil(timed_out) ->
          # The native loop can defer escalation while output is continuously ready.
          relay(owner, managed, os_pid, now() + @escalation_delay, true)

        :ok ->
          relay(owner, managed, os_pid, :infinity, timed_out)

        {:error, reason} when reason in [:no_process, :esrch] ->
          relay(owner, managed, os_pid, :infinity, timed_out)

        {:error, ~c"pid not alive" ++ _} ->
          relay(owner, managed, os_pid, :infinity, timed_out)

        {:error, reason} ->
          exit({:stop_failed, reason})
      end
    else
      receive do
        {:stdout, ^os_pid, bytes} ->
          send(owner, {self(), {:data, bytes}})
          relay(owner, managed, os_pid, deadline, timed_out)

        {:EXIT, ^managed, reason} ->
          send(owner, {self(), {:terminal, outcome(reason, timed_out)}})

        :cancel ->
          cancel(managed)

        {:DOWN, _, :process, _, _} ->
          cancel(managed)
      after
        remaining -> relay(owner, managed, os_pid, deadline, timed_out)
      end
    end
  end

  defp cancel(managed) do
    :exec.stop(managed)

    receive do
      {:EXIT, ^managed, _reason} -> :ok
    after
      @escalation_delay ->
        :exec.stop(managed)

        receive do
          {:EXIT, ^managed, _reason} -> :ok
        end
    end
  end

  defp outcome(:normal, true), do: :timeout
  defp outcome({:exit_status, _}, true), do: :timeout
  defp outcome(:normal, _), do: {:exit, 0}

  defp outcome({:exit_status, status}, _) when status >= 0 do
    case :exec.status(status) do
      {:status, code} -> {:exit, code}
      {:signal, signal, core?} -> {:signal, signal, core?}
    end
  end

  defp outcome(reason, _), do: {:worker_crash, "erlexec child exited: #{inspect(reason)}"}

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
