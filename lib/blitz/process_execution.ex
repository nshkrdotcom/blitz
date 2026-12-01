defmodule Blitz.ProcessExecution do
  @moduledoc false

  alias Blitz.{Command, OutputBuffer, Result}

  def resolve_executable(executable, command) do
    cwd = command.cd || File.cwd!()

    if Path.type(executable) != :relative or Path.basename(executable) != executable do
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
    |> String.split(if(match?({:win32, _}, :os.type()), do: ";", else: ":"))
    |> Enum.find_value(fn directory ->
      executable_path(Path.absname(Path.join(directory, executable), cwd))
    end)
  end

  defp executable_path(path) do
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
          receive_result(port, buffer, command, started)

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
      {:ok, Port.open({:spawn_executable, executable}, port_options(command)), buffer}
    rescue
      error ->
        OutputBuffer.close(buffer)
        reraise error, __STACKTRACE__
    end
  end

  defp port_options(command) do
    env =
      Enum.map(command.env, fn {key, value} ->
        {to_charlist(key), if(is_nil(value), do: false, else: to_charlist(value))}
      end)

    opts = [
      :binary,
      :exit_status,
      :use_stdio,
      :in,
      :stderr_to_stdout,
      {:args, command.args},
      {:env, env}
    ]

    if command.cd, do: [{:cd, Path.absname(command.cd)} | opts], else: opts
  end

  defp receive_result(port, buffer, command, started) do
    {status, buffer} = collect(port, buffer)
    tail = buffer |> OutputBuffer.flush() |> OutputBuffer.tail()
    Result.from_command(command, status, now() - started, tail)
  after
    close_port(port)
    OutputBuffer.close(buffer)
  end

  defp collect(port, buffer) do
    receive do
      {^port, {:data, bytes}} -> collect(port, OutputBuffer.emit(buffer, bytes))
      {^port, {:exit_status, status}} -> {status, buffer}
    end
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
