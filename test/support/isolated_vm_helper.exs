defmodule Blitz.TestSupport.IsolatedVM do
  @moduledoc false

  import ExUnit.Assertions

  # Only tests which actually require a different VM-wide environment use a
  # child VM. Cap fixture schedulers, not the production runner or test suite.
  def executable, do: System.find_executable("elixir") || raise("elixir not on PATH")

  def args(args) do
    ebin = Blitz |> :code.which() |> Path.dirname()
    ["--erl", "+S 2:2 +SDcpu 1 +SDio 1", "-pa", ebin | args]
  end

  def run!(source, bindings \\ [], options \\ []) do
    code = """
    spawn(fn ->
      receive do
      after
        40_000 -> System.halt(124)
      end
    end)
    Mix.start()
    Mix.env(:test)
    Application.ensure_all_started(:crypto)
    Application.ensure_all_started(:ex_unit)
    Code.eval_string(#{inspect("import ExUnit.Assertions\nimport ExUnit.CaptureIO\n" <> source)},
      #{inspect(bindings, limit: :infinity, printable_limit: :infinity)})
    """

    {output, status} =
      command(executable(), args(["-e", code]), options)

    assert status == 0, "isolated VM failed (#{status}):\n#{output}"
    output
  end

  # Keep the child's stdin pipe OPEN, deliberately. An execution regression
  # must fail under live stdin, not pass because the test redirected it.
  # The outer watchdog also applies to --trace's infinite ExUnit timeout.
  def command(program, args, opts \\ []) do
    executable = System.find_executable(program) || raise("executable not found: #{program}")
    env = Keyword.get(opts, :env, [])

    env =
      if List.keymember?(env, "ELIXIR_ERL_OPTIONS", 0),
        do: env,
        else: [{"ELIXIR_ERL_OPTIONS", "+S 2:2 +SDcpu 1 +SDio 1"} | env]

    native_env =
      Enum.map(env, fn {key, value} ->
        {to_charlist(key), if(is_nil(value), do: false, else: to_charlist(value))}
      end)

    options = [
      :binary,
      :exit_status,
      :use_stdio,
      :stderr_to_stdout,
      {:args, args},
      {:env, native_env}
    ]

    options = if opts[:cd], do: [{:cd, opts[:cd]} | options], else: options
    port = Port.open({:spawn_executable, executable}, options)

    try do
      collect(port, System.monotonic_time(:millisecond) + 45_000, [])
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defp collect(port, deadline, chunks) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining == 0 do
      abort!(port, chunks)
    else
      receive do
        {^port, {:data, bytes}} ->
          collect(port, deadline, [bytes | chunks])

        {^port, {:exit_status, status}} ->
          {chunks |> Enum.reverse() |> IO.iodata_to_binary(), status}
      after
        remaining -> abort!(port, chunks)
      end
    end
  end

  defp abort!(port, chunks) do
    # Closing a port alone does not guarantee termination of an OS child.
    # On the POSIX test hosts, also signal the direct child before closing.
    with {:os_pid, pid} <- Port.info(port, :os_pid),
         kill when is_binary(kill) <- System.find_executable("kill") do
      System.cmd(kill, ["-KILL", "--", Integer.to_string(pid)], stderr_to_stdout: true)
    end

    flunk("fixture exceeded its watchdog:\n#{chunks |> Enum.reverse() |> IO.iodata_to_binary()}")
  end
end
