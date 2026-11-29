defmodule Blitz.ProcessExecution do
  @moduledoc false

  alias Blitz.{Command, OutputBuffer, Result}

  @cache_key {__MODULE__, :group_tools}

  def supported?, do: not is_nil(group_tools())

  # One bounded cache entry, invalidated by resolved path and executable identity.
  # Resolution is repeated; replacing a PATH tool or changing PATH cannot reuse
  # another toolchain's capability result.
  def group_tools do
    timeout =
      System.find_executable(if(:os.type() == {:unix, :darwin}, do: "gtimeout", else: "timeout"))

    kill = System.find_executable("kill")
    group_tools_for(timeout, kill, :os.type(), &gnu_timeout?/1)
  end

  @doc false
  def group_tools_for(timeout, kill, platform, probe) do
    identity = {platform, tool_identity(timeout), tool_identity(kill)}

    case :persistent_term.get(@cache_key, nil) do
      {^identity, result} ->
        result

      _ ->
        result =
          if timeout && kill && match?({:unix, _}, platform) && probe.(timeout),
            do: {timeout, kill}

        :persistent_term.put(@cache_key, {identity, result})
        result
    end
  end

  defp tool_identity(nil), do: nil

  defp tool_identity(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} -> {Path.expand(path), stat.size, stat.mtime, stat.ctime, stat.inode}
      {:error, reason} -> {path, reason}
    end
  end

  defp gnu_timeout?(executable) do
    match?(
      {_, 0},
      System.cmd(executable, ["--kill-after=1s", "0", "true"], stderr_to_stdout: true)
    )
  rescue
    ErlangError -> false
  end

  @doc false
  def run(command, opts \\ []) do
    command = Command.new(command)
    opts = Map.new(opts)
    timeout = Map.get(opts, :timeout, :infinity)
    group = Map.get_lazy(opts, :group, &group_tools/0)

    unless timeout == :infinity or (is_integer(timeout) and timeout > 0),
      do: raise(ArgumentError, "timeout must be a positive integer or :infinity")

    trusted_probe? =
      Map.get(opts, :trusted_probe?, false) and match?({:unix, _}, :os.type()) and
        not is_nil(System.find_executable("kill"))

    if timeout != :infinity and is_nil(group) and not trusted_probe?,
      do: raise(ArgumentError, "finite timeout requires GNU timeout and kill (gtimeout on macOS)")

    options = Map.merge(%{announce?: false, emit_output?: false, prefix_output?: true}, opts)
    options = Map.merge(options, %{timeout: timeout, group: group})
    options = Map.put_new(options, :cleanup_context, Process.get({__MODULE__, :cleanup_context}))
    store = Map.get(options, :tail_store)
    index = Map.get(options, :tail_store_key)
    execute(command, index, options, store)
  end

  # Protocol consumers need exact bytes, not line tails or an intermediate
  # log file. Use the same registered guardian and deadline as normal commands.
  @doc false
  def capture(command, timeout, limit)
      when is_integer(timeout) and timeout > 0 and is_integer(limit) and limit > 0 do
    case group_tools() do
      nil ->
        {:unknown, :bounded_process_cleanup_unavailable}

      group ->
        options = %{
          group: group,
          timeout: timeout,
          cleanup_context: Process.get({__MODULE__, :cleanup_context})
        }

        command
        |> Command.new()
        |> collect_command(options, {:capture, [], limit})
        |> capture_result()
    end
  rescue
    _error -> {:unknown, {:probe_exit, :startup_error, nil}}
  catch
    :exit, _reason -> {:unknown, :probe_worker_exit}
  end

  defp capture_result({0, {:capture, chunks, _remaining}}),
    do: {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}

  defp capture_result({:overflow, _buffer}), do: {:unknown, :probe_response_too_large}
  defp capture_result({:timeout, _buffer}), do: {:unknown, {:probe_exit, :timeout, nil}}
  defp capture_result({code, _buffer}), do: {:unknown, {:probe_exit, :exit, code}}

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
            tail_store_key: index,
            tail_limit: Map.get(options, :tail_limit, 50)
          )

        try do
          {outcome, buffer} = collect_command(command, options, buffer)
          buffer = OutputBuffer.flush(buffer)
          output_metrics(options, index, OutputBuffer.metrics(buffer))
          tail = OutputBuffer.tail(buffer)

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
            stored_tail(store, index),
            Exception.format_banner(:error, error)
          )
      end

    announce_completion(result, options)
    result
  end

  defp collect_command(command, options, buffer) do
    executable =
      resolve_executable(command.command, command) ||
        raise(ArgumentError, "executable unavailable: #{command.command}")

    {executable, args} = with_watchdog({executable, command.args}, options)
    owner = self()

    {guard, monitor} =
      spawn_monitor(fn -> own_port(owner, executable, args, command, options) end)

    try do
      receive do
        {^guard, {:port, port}} -> collect(port, buffer, guard, monitor)
        {^guard, {:startup_error, kind, reason, stack}} -> :erlang.raise(kind, reason, stack)
        {:DOWN, ^monitor, :process, ^guard, reason} -> exit({:process_guard_crash, reason})
      end
    after
      if Process.alive?(guard) do
        send(guard, :finished)

        receive do
          {:DOWN, ^monitor, :process, ^guard, _reason} -> :ok
        end
      else
        Process.demonitor(monitor, [:flush])
      end
    end
  end

  @doc false
  def resolve_executable(executable, command) do
    if String.contains?(executable, "/") or Path.type(executable) == :absolute do
      executable_path(Path.expand(executable, command.cd || File.cwd!()))
    else
      find_executable(executable, List.keyfind(command.env, "PATH", 0), command.cd)
    end
  end

  defp find_executable(executable, {"PATH", path}, cwd) when is_binary(path) do
    separator = if match?({:win32, _}, :os.type()), do: ";", else: ":"
    cwd = cwd || File.cwd!()

    path
    |> String.split(separator)
    |> Enum.find_value(fn directory ->
      executable_path(Path.expand(Path.join(directory, executable), cwd))
    end)
  end

  defp find_executable(_executable, {"PATH", nil}, _cwd), do: nil
  defp find_executable(executable, nil, _cwd), do: System.find_executable(executable)

  defp executable_path(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} ->
        if Bitwise.band(mode, 0o111) != 0 or match?({:win32, _}, :os.type()), do: path

      _ ->
        nil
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

  defp collect(port, buffer, guard, monitor) do
    receive do
      {^port, {:data, data}, ^guard, acknowledgement} ->
        case consume_chunk(buffer, data) do
          {:ok, next} ->
            send(guard, {:output_consumed, acknowledgement})
            collect(port, next, guard, monitor)

          :overflow ->
            {:overflow, buffer}
        end

      {^port, {:exit_status, code}} ->
        {code, buffer}

      {^port, :blitz_timeout} ->
        {:timeout, buffer}

      {:blitz_guard_failed, ^guard, reason} ->
        exit({:process_guard_crash, reason})

      {:DOWN, ^monitor, :process, ^guard, reason} ->
        exit({:process_guard_crash, reason})
    end
  end

  defp consume_chunk({:capture, chunks, remaining}, data) do
    size = byte_size(data)

    if size <= remaining,
      do: {:ok, {:capture, [data | chunks], remaining - size}},
      else: :overflow
  end

  defp consume_chunk(%OutputBuffer{} = buffer, data), do: {:ok, OutputBuffer.emit(buffer, data)}

  defp watchdog_seconds(:infinity), do: "0"
  defp watchdog_seconds(milliseconds), do: "#{div(milliseconds + 999, 1000) + 2}s"

  # The guardian registers before creating the OS process. It owns the port so
  # there is no worker-death gap between Port.open and learning the group PID.
  # All data/status messages have this one sender and retain port order.
  defp own_port(owner, executable, args, command, options) do
    Process.flag(:trap_exit, true)
    owner_ref = Process.monitor(owner)
    context = options.cleanup_context
    coordinator_ref = if context && context.coordinator, do: Process.monitor(context.coordinator)
    registry = if context, do: context.registry
    sink = Map.get(options, :lifecycle_sink)
    register_guard(registry, owner)

    try do
      if authorize_guard(context, coordinator_ref, owner_ref, owner) do
        open_guarded_port(
          owner,
          owner_ref,
          coordinator_ref,
          executable,
          args,
          command,
          options,
          sink
        )
      end
    after
      Process.demonitor(owner_ref, [:flush])
      if coordinator_ref, do: Process.demonitor(coordinator_ref, [:flush])
    end
  end

  defp authorize_guard(_context, nil, _owner_ref, owner), do: Process.alive?(owner)

  defp authorize_guard(context, coordinator_ref, owner_ref, owner) do
    token = make_ref()
    send(context.coordinator, {:blitz_guard_register, self(), owner, token})

    receive do
      {:blitz_guard_registered, ^token, :ok} -> Process.alive?(owner)
      {:blitz_guard_registered, ^token, :cancel} -> false
      {:DOWN, ^coordinator_ref, :process, _pid, _reason} -> false
      {:DOWN, ^owner_ref, :process, ^owner, _reason} -> false
    end
  end

  defp open_guarded_port(
         owner,
         owner_ref,
         coordinator_ref,
         executable,
         args,
         command,
         options,
         sink
       ) do
    case open_port(executable, port_options(command, args)) do
      {:ok, port} ->
        pid =
          case Port.info(port, :os_pid) do
            {:os_pid, pid} -> pid
            nil -> nil
          end

        Process.put({__MODULE__, :group_pid}, pid)
        Process.put({__MODULE__, :cleaned?}, false)
        send(owner, {self(), {:port, port}})
        lifecycle(sink, :started, %{worker: owner, guard: self(), group_pid: pid})
        deadline = if options.timeout == :infinity, do: :infinity, else: now() + options.timeout

        reason =
          try do
            guard_loop(port, owner, owner_ref, coordinator_ref, deadline, options.group)
          catch
            _kind, reason ->
              send(owner, {:blitz_guard_failed, self(), reason})
              :guard_error
          after
            cleanup_once(port, options.group)
          end

        lifecycle(sink, :cleaned, %{worker: owner, group_pid: pid, reason: reason})

      {:error, kind, reason, stack} ->
        send(owner, {self(), {:startup_error, kind, reason, stack}})
    end
  end

  defp open_port(executable, options) do
    {:ok, Port.open({:spawn_executable, executable}, options)}
  catch
    kind, reason -> {:error, kind, reason, __STACKTRACE__}
  end

  defp guard_loop(port, owner, owner_ref, coordinator_ref, deadline, group, terminal \\ nil) do
    remaining =
      if terminal,
        do: 0,
        else: if(deadline == :infinity, do: :infinity, else: max(0, deadline - now()))

    receive do
      {^port, {:data, data}} ->
        acknowledgement = make_ref()
        send(owner, {port, {:data, data}, self(), acknowledgement})

        await_output(
          port,
          owner,
          owner_ref,
          coordinator_ref,
          deadline,
          group,
          terminal,
          acknowledgement
        )

      {^port, {:exit_status, code}} ->
        cleanup_once(port, group, true)

        guard_loop(
          port,
          owner,
          owner_ref,
          coordinator_ref,
          :infinity,
          group,
          terminal || {:exit, code}
        )

      :finished ->
        :finished

      {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
        :owner_down

      {:DOWN, ref, :process, _pid, _reason} when ref == coordinator_ref ->
        :coordinator_down

      {:EXIT, ^port, _reason} ->
        guard_loop(port, owner, owner_ref, coordinator_ref, deadline, group, terminal)
    after
      remaining ->
        if terminal do
          send_terminal(owner, port, terminal)
          await_finished(owner, owner_ref, coordinator_ref)
        else
          cleanup_once(port, group)
          guard_loop(port, owner, owner_ref, coordinator_ref, :infinity, group, :timeout)
        end
    end
  end

  # There is only one forwarded chunk in flight. Control and terminal messages
  # remain responsive while the line-oriented consumer is blocked on its IO
  # leader; no duplicate unbounded forwarding queue is introduced.
  defp await_output(
         port,
         owner,
         owner_ref,
         coordinator_ref,
         deadline,
         group,
         terminal,
         acknowledgement
       ) do
    remaining =
      if not is_nil(terminal) or deadline == :infinity,
        do: :infinity,
        else: max(0, deadline - now())

    receive do
      {:output_consumed, ^acknowledgement} ->
        guard_loop(port, owner, owner_ref, coordinator_ref, deadline, group, terminal)

      {^port, {:exit_status, code}} ->
        cleanup_once(port, group, true)

        await_output(
          port,
          owner,
          owner_ref,
          coordinator_ref,
          :infinity,
          group,
          terminal || {:exit, code},
          acknowledgement
        )

      :finished ->
        :finished

      {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
        :owner_down

      {:DOWN, ref, :process, _pid, _reason} when ref == coordinator_ref ->
        :coordinator_down

      {:EXIT, ^port, _reason} ->
        await_output(
          port,
          owner,
          owner_ref,
          coordinator_ref,
          deadline,
          group,
          terminal,
          acknowledgement
        )
    after
      remaining ->
        cleanup_once(port, group)

        await_output(
          port,
          owner,
          owner_ref,
          coordinator_ref,
          :infinity,
          group,
          :timeout,
          acknowledgement
        )
    end
  end

  defp send_terminal(owner, port, {:exit, code}), do: send(owner, {port, {:exit_status, code}})
  defp send_terminal(owner, port, :timeout), do: send(owner, {port, :blitz_timeout})

  defp await_finished(owner, owner_ref, coordinator_ref) do
    receive do
      :finished -> :finished
      {:DOWN, ^owner_ref, :process, ^owner, _reason} -> :owner_down
      {:DOWN, ref, :process, _pid, _reason} when ref == coordinator_ref -> :coordinator_down
    end
  end

  defp cleanup_port(port, group, pid, exited?) do
    running? = not exited? and not is_nil(Port.info(port))

    case {group, pid} do
      {{_timeout, kill}, pid} when is_integer(pid) -> kill_group(kill, pid, running?)
      {nil, pid} when is_integer(pid) -> if running?, do: kill_process(pid)
      _ -> :ok
    end

    if running?, do: await_port_exit(port)
    if Port.info(port), do: Port.close(port)
    :ok
  end

  defp await_port_exit(port) do
    receive do
      {^port, {:exit_status, _status}} -> :ok
      {:EXIT, ^port, _reason} -> :ok
    after
      1_000 -> :ok
    end
  end

  defp register_guard(nil, _owner), do: :ok

  defp register_guard(registry, owner) do
    if :ets.info(registry) != :undefined,
      do: :ets.insert(registry, {self(), self(), {:guard, owner}})

    :ok
  rescue
    ArgumentError -> :ok
  end

  defp lifecycle(pid, event, fields) when is_pid(pid),
    do: send(pid, {:blitz_process, event, fields})

  defp lifecycle(fun, event, fields) when is_function(fun, 2), do: fun.(event, fields)
  defp lifecycle(_sink, _event, _fields), do: :ok

  defp output_metrics(%{output_event_sink: sink}, index, metrics) when is_pid(sink),
    do: send(sink, {:blitz_output_metrics, index, metrics})

  defp output_metrics(_options, _index, _metrics), do: :ok

  defp cleanup_once(port, group, exited? \\ false) do
    unless Process.get({__MODULE__, :cleaned?}, false) do
      pid = Process.get({__MODULE__, :group_pid})
      cleanup_port(port, group, pid, exited?)
      Process.put({__MODULE__, :cleaned?}, true)
    end

    :ok
  end

  defp kill_process(pid) do
    case System.find_executable("kill") do
      executable when is_binary(executable) ->
        _ = System.cmd(executable, ["-KILL", "--", to_string(pid)], stderr_to_stdout: true)
        :ok

      _ ->
        :ok
    end
  end

  defp kill_group(kill, pid, fallback?) do
    case System.cmd(kill, ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      _ ->
        if fallback? do
          _ = System.cmd(kill, ["-KILL", "--", "#{pid}"], stderr_to_stdout: true)
          _ = System.cmd(kill, ["-KILL", "--", "-#{pid}"], stderr_to_stdout: true)
        end

        :ok
    end
  end

  def announce_completion(_result, %{announce?: false}), do: :ok

  def announce_completion(result, _options) do
    status =
      case result.failure_kind do
        nil -> "ok"
        :exit -> "failed (#{result.exit_code})"
        other -> to_string(other)
      end

    IO.puts("<== #{result.id}: #{status} in #{result.duration_ms}ms")
  end

  defp stored_tail(nil, _index), do: []
  defp stored_tail(store, index), do: OutputBuffer.tail_from_store(store, index)

  defp now, do: System.monotonic_time(:millisecond)
end
