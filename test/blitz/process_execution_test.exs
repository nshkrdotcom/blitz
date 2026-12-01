defmodule Blitz.ProcessExecutionTest do
  use ExUnit.Case, async: true

  alias Blitz.TestSupport.CommandGate, as: Gate

  @opts [announce?: false, emit_output?: false, budget: [cpu: 1]]

  test "runs without utilities on the child PATH" do
    command =
      Blitz.command(
        id: "argv",
        command: "/bin/sh",
        args: ["-c", ~S|printf '<%s>\n' "$@"|, "sh", "", "héllo world", "\$(false); *"],
        env: [{"PATH", ""}]
      )

    assert {:ok, [[%{output_tail: ["<>", "<héllo world>", "<$(false); *>"]}]]} =
             Blitz.run([%{commands: [command]}], @opts)
  end

  test "commands receive EOF on stdin" do
    command = Blitz.command(id: "stdin", command: "sh", args: ["-c", "read line; exit $?"])

    assert {:error, %Blitz.Error{}, [[%{exit_code: 1}]]} =
             Blitz.run([%{commands: [command]}], @opts)
  end

  @tag :tmp_dir
  test "reports invalid native invocation inputs at startup", %{tmp_dir: root} do
    commands = [
      Blitz.command(id: "missing", command: Path.join(root, "missing"), cd: root),
      Blitz.command(id: "invalid-cwd", command: "/bin/sh", cd: Path.join(root, "absent")),
      Blitz.command(id: "invalid-arg", command: "/bin/sh", args: [<<0>>]),
      Blitz.command(id: "invalid-env", command: "/bin/sh", env: [{"A=B", "invalid"}])
    ]

    assert {:error, %Blitz.Error{}, [results]} = Blitz.run([%{commands: commands}], @opts)
    assert Enum.all?(results, &(&1.failure_kind == :startup_error))
    assert [missing, cwd, arg, env] = Enum.map(results, & &1.failure_reason)
    assert missing =~ "executable unavailable"
    assert cwd =~ "working directory unavailable"
    assert arg =~ "must not contain null bytes"
    assert env =~ "invalid command environment entry"
  end

  test "rapid exits deliver the last partial output across concurrent invocations" do
    1..50
    |> Task.async_stream(
      fn id ->
        output = Integer.to_string(id)
        command = Blitz.command(id: id, command: "printf", args: ["%s", output])
        assert {:ok, [[%{output_tail: [^output]}]]} = Blitz.run([%{commands: [command]}], @opts)
      end,
      max_concurrency: 4,
      timeout: 30_000
    )
    |> Enum.each(fn {:ok, _} -> :ok end)
  end

  @tag :tmp_dir
  test "resolves executable relative to child PATH and preserves argv and environment", %{
    tmp_dir: root
  } do
    File.mkdir_p!(Path.join(root, "bin"))
    executable = Path.join(root, "bin/fixture")

    File.write!(
      executable,
      "#!/bin/sh\nprintf '%s\\n' \"$1\" \"$2\" \"$3\" \"$FIXTURE_INPUT\" \"${HOME-unset}\"\n"
    )

    File.chmod!(executable, 0o755)

    command =
      Blitz.command(
        id: "exact",
        command: "fixture",
        cd: root,
        args: ["a b", "--", "*"],
        env: [{"PATH", "bin:/usr/bin:/bin"}, {"FIXTURE_INPUT", "hello"}, {"HOME", nil}]
      )

    assert {:ok, [[result]]} = Blitz.run([%{commands: [command]}], @opts)
    assert result.output_tail == ["a b", "--", "*", "hello", "unset"]
    assert result.command == "fixture"
    assert result.args == ["a b", "--", "*"]
  end

  @tag :tmp_dir
  test "missing prerequisites fail before external execution", %{tmp_dir: root} do
    marker = Path.join(root, "marker")

    command =
      Blitz.command(
        id: "missing",
        command: "sh",
        args: ["-c", "touch \"$1\"", "sh", marker],
        cd: root,
        requires: ["missing"]
      )

    assert {:error, %Blitz.Error{}, [[result]]} = Blitz.run([%{commands: [command]}], @opts)
    assert result.failure_kind == :startup_error
    refute File.exists?(marker)
  end

  @tag :tmp_dir
  test "large partial output is bounded in the tail but preserved in the log", %{tmp_dir: root} do
    log = Path.join(root, "output.log")

    command =
      Blitz.command(
        id: "large",
        command: "sh",
        output_path: log,
        args: ["-c", "head -c 100000 /dev/zero | tr '\\000' x; printf '\\n'"]
      )

    assert {:ok, [[result]]} = Blitz.run([%{commands: [command]}], @opts)
    assert [line] = result.output_tail
    assert byte_size(line) < 16_500
    assert String.ends_with?(line, "[line truncated]")
    assert File.stat!(log).size == 100_001
  end

  test "invocation death closes the worker port and leaves pending work unadmitted" do
    with_active_command(fn gate, caller, worker ->
      {port, scheduler} = worker_links(worker)
      port_ref = :erlang.monitor(:port, port)
      worker_ref = Process.monitor(worker)
      scheduler_ref = Process.monitor(scheduler)

      assert Task.shutdown(caller, :brutal_kill) == nil
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}, 30_000
      assert_receive {:DOWN, ^scheduler_ref, :process, ^scheduler, :normal}, 30_000
      assert_receive {:DOWN, ^port_ref, :port, ^port, _}, 30_000
      assert Port.info(port) == nil
      refute Gate.output(gate) =~ "==> pending:"
    end)
  end

  test "unexpected worker death closes its port and stops admission even without fail-fast" do
    with_active_command(fn gate, caller, worker ->
      {port, _scheduler} = worker_links(worker)
      port_ref = :erlang.monitor(:port, port)
      Process.exit(worker, :kill)

      assert {:error, %Blitz.Error{}, [[%{failure_kind: :worker_crash, output_tail: ["ready"]}]]} =
               Gate.await(caller)

      assert_receive {:DOWN, ^port_ref, :port, ^port, _}, 30_000
      assert Port.info(port) == nil
      refute Gate.output(gate) =~ "==> pending:"
    end)
  end

  test "scheduler death closes a linked worker's port" do
    with_active_command(fn gate, caller, worker ->
      Process.unlink(caller.pid)
      {port, scheduler} = worker_links(worker)
      port_ref = :erlang.monitor(:port, port)
      worker_ref = Process.monitor(worker)
      Process.exit(scheduler, :kill)
      assert {:exit, _} = Task.yield(caller, 30_000)
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}, 30_000
      assert_receive {:DOWN, ^port_ref, :port, ^port, _}, 30_000
      assert Port.info(port) == nil
      refute Gate.output(gate) =~ "==> pending:"
    end)
  end

  defp with_active_command(fun) do
    Gate.with_blocked_command(fn command, listener ->
      Gate.with_gate(&with_active_gate(&1, command, listener, fun))
    end)
  end

  defp with_active_gate(gate, command, listener, fun) do
    stages = [%{commands: [%{command | id: "active"}, Gate.command("pending", "pending")]}]
    caller = Gate.run(gate, fn -> Blitz.run(stages, budget: [cpu: 1]) end)
    %{"ready" => {worker, _, _}} = Gate.starts(gate, ["ready"])
    Gate.with_connection(listener, fn _socket -> fun.(gate, caller, worker) end)
  end

  defp worker_links(worker) do
    {:links, links} = Process.info(worker, :links)
    [port] = Enum.filter(links, &is_port/1)
    [scheduler] = Enum.filter(links, &is_pid/1)
    assert Port.info(port, :connected) == {:connected, worker}
    {port, scheduler}
  end
end
