defmodule Blitz.ProcessExecution do
  @moduledoc false

  alias Blitz.{Command, OutputBuffer, Result}

  @doc false
  def execution_options!(options) do
    group = group_tools()

    if options.timeout != :infinity and is_nil(group),
      do: raise(ArgumentError, "finite timeout requires GNU timeout and kill (gtimeout on macOS)")

    Map.put(options, :group, group)
  end

  @doc false
  def group_tools_available?, do: not is_nil(group_tools())

  defp group_tools do
    timeout =
      if :os.type() == {:unix, :darwin},
        do: System.find_executable("gtimeout"),
        else: System.find_executable("timeout")

    kill = System.find_executable("kill")

    # No probe or wrapper is necessary on systems without these optional tools.
    # Check the actual GNU implementation before relying on its group semantics.
    with {:unix, _} <- :os.type(),
         timeout when is_binary(timeout) <- timeout,
         kill when is_binary(kill) <- kill,
         {version, 0} <- helper_command(timeout, ["--version"]),
         true <- String.contains?(version, "GNU coreutils") do
      {timeout, kill}
    else
      _ -> nil
    end
  rescue
    ErlangError -> nil
  end

  def resolve_executable(executable, command) do
    cwd = command.cd || File.cwd!()

    if Path.type(executable) != :relative or Path.basename(executable) != executable do
      executable_path(Path.absname(executable, cwd), command)
    else
      resolve_on_path(executable, child_path(command), cwd, command)
    end
  end

  defp child_path(command) do
    case List.keyfind(command.env, "PATH", 0) do
      {"PATH", value} -> value
      nil -> System.get_env("PATH")
    end
  end

  defp resolve_on_path(_executable, nil, _cwd, _command), do: nil

  defp resolve_on_path(executable, path, cwd, command) do
    path
    |> String.split(if(match?({:win32, _}, :os.type()), do: ";", else: ":"))
    |> Enum.find_value(fn directory ->
      executable_path(Path.absname(Path.join(directory, executable), cwd), command)
    end)
  end

  defp executable_path(path, command) do
    if match?({:win32, _}, :os.type()) and Path.extname(path) == "" do
      extensions =
        case List.keyfind(command.env, "PATHEXT", 0) do
          {_, value} -> value || ""
          nil -> System.get_env("PATHEXT") || ".COM;.EXE;.BAT;.CMD"
        end

      Enum.find_value(
        [path | Enum.map(String.split(extensions, ";", trim: true), &(path <> &1))],
        &executable_file/1
      )
    else
      executable_file(path)
    end
  end

  defp executable_file(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} ->
        if match?({:win32, _}, :os.type()) or Bitwise.band(mode, 0o111) != 0, do: path

      _ ->
        nil
    end
  end

  def execute(command, options, table, index) do
    started = now()

    if options.announce?,
      do: IO.puts("==> #{command.id}: #{Enum.join([command.command | command.args], " ")}")

    result =
      case prepare(command, options, table, index) do
        {:ok, port, buffer} ->
          receive_result(port, buffer, command, started, options)

        {:error, reason} ->
          Result.startup_error(command, now() - started, [], reason)
      end

    announce_completion(result, options)
    result
  end

  defp prepare(command, options, table, index) do
    case Command.missing_requirements(command) do
      [] -> open_command(command, options, table, index)
      missing -> {:error, "missing required paths: #{inspect(missing)}"}
    end
  rescue
    error -> {:error, Exception.format_banner(:error, error)}
  end

  defp open_command(command, options, table, index) do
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

    try do
      {program, args} = invocation(executable, command.args, options)
      port = open_noninteractive(program, args, port_options(command, options))
      {:ok, port, buffer}
    rescue
      error ->
        OutputBuffer.close(buffer)
        reraise error, __STACKTRACE__
    end
  end

  defp invocation(executable, args, %{group: nil}), do: {executable, args}

  defp invocation(executable, args, %{group: {timeout, _}, timeout: duration}) do
    # The native watchdog is a backstop if the worker is blocked writing output.
    # The BEAM deadline normally classifies the timeout before this backstop.
    seconds = if duration == :infinity, do: "0", else: "#{div(duration + 999, 1_000) + 2}s"
    {timeout, ["--kill-after=1s", seconds, executable | args]}
  end

  defp port_options(command, options) do
    env =
      Enum.map(child_env(command, options), fn {key, value} ->
        {to_charlist(key), if(is_nil(value), do: false, else: to_charlist(value))}
      end)

    opts = [
      :binary,
      :exit_status,
      :use_stdio,
      :in,
      :stderr_to_stdout,
      {:env, env}
    ]

    if command.cd, do: [{:cd, Path.absname(command.cd)} | opts], else: opts
  end

  # A read-only OTP port does not redirect fd 0 on Unix. A bidirectional
  # port would instead leave an open input pipe. Use a fixed POSIX exec
  # redirection; the resolved executable and each argument remain separate.
  # The shell replaces itself, including when the executable is GNU timeout.
  @doc false
  def open_noninteractive(program, args, opts) do
    {program, args} =
      case :os.type() do
        {:unix, _} -> {"/bin/sh", ["-c", ~S(exec "$@" </dev/null), "blitz", program | args]}
        _ -> {program, args}
      end

    Port.open({:spawn_executable, program}, [{:args, args} | opts])
  end

  # Optional tool detection and signaling must not wait indefinitely on a
  # broken PATH helper. Only small diagnostic output is needed here.
  defp helper_command(program, args) do
    port =
      open_noninteractive(program, args, [
        :binary,
        :exit_status,
        :use_stdio,
        :in,
        :stderr_to_stdout
      ])

    try do
      helper_result(port, now() + 2_000, "")
    after
      close_port(port)
    end
  end

  defp helper_result(port, deadline, output) do
    remaining = max(deadline - now(), 0)

    receive do
      {^port, {:data, bytes}} when byte_size(output) + byte_size(bytes) <= 65_536 ->
        if remaining > 0, do: helper_result(port, deadline, output <> bytes), else: :unknown

      {^port, {:exit_status, status}} ->
        {output, status}

      {^port, {:data, _}} ->
        :unknown
    after
      remaining -> :unknown
    end
  end

  # Preserve Mix's interactive ANSI presentation without replacing the requested
  # executable or argv. The established Elixir VM option is child-local only.
  def child_env(command, options) do
    env = command.env

    if options.emit_output? and Path.basename(command.command) == "mix" and
         IO.ANSI.enabled?() and "--no-color" not in command.args and
         not List.keymember?(env, "ELIXIR_ERL_OPTIONS", 0) do
      inherited = System.get_env("ELIXIR_ERL_OPTIONS") || ""
      [{"ELIXIR_ERL_OPTIONS", String.trim(inherited <> " -elixir ansi_enabled true")} | env]
    else
      env
    end
  end

  defp receive_result(port, buffer, command, started, options) do
    guard = guard_owner(port, options.group)
    deadline = if options.timeout == :infinity, do: :infinity, else: now() + options.timeout

    try do
      {status, buffer} = collect(port, buffer, deadline)

      buffer =
        if status == :timeout do
          terminate(port, options.group)
          drain_output(port, buffer)
        else
          buffer
        end

      tail = buffer |> OutputBuffer.flush() |> OutputBuffer.tail()

      case status do
        :timeout -> Result.timeout(command, now() - started, tail, options.timeout)
        code -> Result.from_command(command, code, now() - started, tail)
      end
    after
      if Port.info(port), do: terminate(port, options.group)
      if guard, do: send(guard, :finished)
      OutputBuffer.close(buffer)
    end
  end

  defp collect(port, buffer, deadline) do
    remaining = if deadline == :infinity, do: :infinity, else: max(deadline - now(), 0)

    # Prefer an already-delivered terminal status at the deadline boundary.
    if remaining == 0 do
      receive do
        {^port, {:exit_status, status}} -> {status, drain_output(port, buffer)}
      after
        0 -> {:timeout, buffer}
      end
    else
      receive do
        {^port, {:data, bytes}} -> collect(port, OutputBuffer.emit(buffer, bytes), deadline)
        {^port, {:exit_status, status}} -> {status, buffer}
      after
        remaining -> {:timeout, buffer}
      end
    end
  end

  defp drain_output(port, buffer) do
    receive do
      {^port, {:data, bytes}} -> drain_output(port, OutputBuffer.emit(buffer, bytes))
    after
      0 -> buffer
    end
  end

  # The released optional group-supervision mechanism. Native direct execution
  # does not create a watcher, and no scheduler-level guardian registry exists.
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
      {{_, kill}, {:os_pid, pid}} -> kill_group(kill, pid)
      _ -> :ok
    end

    close_port(port)
  end

  defp kill_group(kill, pid) do
    # Signal only the isolated group established by GNU timeout. If the
    # wrapper has not established its group yet, stop its direct PID as well.
    case helper_command(kill, ["-KILL", "--", "-#{pid}"]) do
      {_, 0} ->
        :ok

      _ ->
        _ = helper_command(kill, ["-KILL", "--", "#{pid}"])
        _ = helper_command(kill, ["-KILL", "--", "-#{pid}"])
        :ok
    end
  rescue
    ErlangError -> :ok
  end

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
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
