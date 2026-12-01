defmodule Blitz.ProcessExecutionTest do
  use ExUnit.Case, async: true

  alias Blitz.TestSupport.CommandGate, as: Gate

  @opts [announce?: false, emit_output?: false, budget: [cpu: 1]]

  test "runs with either deadline and no utilities on the child PATH" do
    command =
      Blitz.command(
        id: "argv",
        command: "/bin/sh",
        args: ["-c", ~S|printf '<%s>\n' "$@"|, "sh", "", "héllo world", "\$(false); *"],
        env: [{"PATH", ""}]
      )

    for timeout <- [:infinity, 5_000] do
      assert {:ok, [[%{output_tail: ["<>", "<héllo world>", "<\$(false); *>"]}]]} =
               Blitz.run([%{commands: [command]}], Keyword.put(@opts, :timeout, timeout))
    end
  end

  test "classifies an externally delivered signal independently of the deadline" do
    command = Blitz.command(id: "signal", command: "sh", args: ["-c", "kill -TERM $$"])

    assert {:error, %Blitz.Error{}, [[result]]} =
             Blitz.run([%{commands: [command]}], Keyword.put(@opts, :timeout, 5_000))

    assert result.failure_kind == :signal
    assert result.failure_reason == "terminated by sigterm"
    assert is_nil(result.exit_code)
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
      max_concurrency: 4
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

  @tag :tmp_dir
  test "normal exit cleans up background children", %{tmp_dir: root} do
    pidfile = Path.join(root, "pid")

    command =
      Blitz.command(
        id: "background",
        command: "sh",
        cd: root,
        args: ["-c", "sleep 30 >/dev/null 2>&1 </dev/null & echo $! > pid"]
      )

    assert {:ok, [[%{exit_code: 0}]]} = Blitz.run([%{commands: [command]}], @opts)
    assert_stopped(pidfile)
  end

  @tag :tmp_dir
  test "invocation death cleans the child group even while output is blocked", %{tmp_dir: root} do
    pidfile = Path.join(root, "pid")

    command =
      Blitz.command(
        id: "blocked",
        command: "sh",
        cd: root,
        args: ["-c", "sleep 30 & echo $! > pid; printf 'ready\\n'; wait", "ready"]
      )

    Gate.with_gate(fn gate ->
      task = Gate.run(gate, fn -> Blitz.run([%{commands: [command]}]) end)
      %{"ready" => _token} = Gate.starts(gate, ["ready"])
      assert Task.shutdown(task, :brutal_kill) == nil
      assert_stopped(pidfile)
    end)
  end

  @tag :tmp_dir
  test "deadline kills the external group while its output consumer is blocked", %{tmp_dir: root} do
    pidfile = Path.join(root, "pid")

    command =
      Blitz.command(
        id: "blocked",
        command: "sh",
        cd: root,
        args: ["-c", "sleep 30 & echo $! > pid; printf 'ready\\n'; wait", "ready"]
      )

    Gate.with_gate(fn gate ->
      task = Gate.run(gate, fn -> Blitz.run([%{commands: [command]}], timeout: 2_000) end)
      %{"ready" => token} = Gate.starts(gate, ["ready"])
      assert_stopped(pidfile)
      Gate.release(token)
      Gate.completion(gate, "blocked")

      assert {:error, %Blitz.Error{}, [[%{failure_kind: :timeout, output_tail: ["ready"]}]]} =
               Gate.await(task)
    end)
  end

  test "deadline interrupts continuous output from a leader that ignores SIGTERM" do
    command =
      Blitz.command(
        id: "continuous",
        command: "sh",
        args: ["-c", "trap '' TERM; printf 'ready\\n'; while :; do printf x; done"]
      )

    assert {:error, %Blitz.Error{}, [[result]]} =
             Blitz.run([%{commands: [command]}], Keyword.put(@opts, :timeout, 150))

    assert result.failure_kind == :timeout
    assert List.last(result.output_tail) =~ "[line truncated]"
  end

  @tag :tmp_dir
  test "worker death ends the native leader before the runner returns", %{tmp_dir: root} do
    command =
      Blitz.command(
        id: "worker-death",
        command: "sh",
        cd: root,
        args: ["-c", "echo $$ > pid; printf 'ready\\n'; exec sleep 30", "ready"]
      )

    Gate.with_gate(fn gate ->
      task = Gate.run(gate, fn -> Blitz.run([%{commands: [command]}]) end)
      %{"ready" => {worker, _, _}} = Gate.starts(gate, ["ready"])
      Process.exit(worker, :kill)

      assert {:error, %Blitz.Error{}, [[%{failure_kind: :worker_crash}]]} = Gate.await(task)
      assert File.read!(Path.join(root, "pid")) |> String.trim() |> Gate.stopped?()
    end)
  end

  @tag :tmp_dir
  test "scheduler death ends a native command with blocked output", %{tmp_dir: root} do
    command =
      Blitz.command(
        id: "scheduler-death",
        command: "sh",
        cd: root,
        args: ["-c", "echo $$ > pid; printf 'ready\\n'; exec sleep 30", "ready"]
      )

    Gate.with_gate(fn gate ->
      caller = Gate.run(gate, fn -> Blitz.run([%{commands: [command]}]) end)
      Process.unlink(caller.pid)
      %{"ready" => {worker, _, _}} = Gate.starts(gate, ["ready"])
      {:links, [scheduler]} = Process.info(worker, :links)
      Process.exit(scheduler, :kill)
      assert {:exit, _} = Task.yield(caller, 5_000)
      assert_stopped(Path.join(root, "pid"))
    end)
  end

  @tag :tmp_dir
  test "repeated cancellation at launch leaves no running leader", %{tmp_dir: root} do
    for attempt <- 1..30 do
      filename = "launch-#{attempt}"
      pidfile = Path.join(root, filename)

      command =
        Blitz.command(
          id: "launch-race",
          command: "sh",
          cd: root,
          args: ["-c", ~S|echo $$ > "$1"; exec sleep 10|, "sh", filename]
        )

      Gate.with_gate(fn gate ->
        task = Gate.run(gate, fn -> Blitz.run([%{commands: [command]}]) end)
        {^filename, {worker, _, _} = token} = Gate.launch(gate)
        if rem(attempt, 2) == 0, do: Gate.release(token)
        Process.exit(worker, :kill)
        assert {:error, %Blitz.Error{}, [[%{failure_kind: :worker_crash}]]} = Gate.await(task)
        if File.exists?(pidfile), do: assert_stopped(pidfile)
      end)
    end
  end

  defp assert_stopped(path) do
    pid = path |> File.read!() |> String.trim()
    assert pid =~ ~r/^\d+$/
    assert eventually_stopped?(pid, System.monotonic_time(:millisecond) + 10_000)
  end

  defp eventually_stopped?(pid, deadline) do
    if Gate.stopped?(pid) do
      true
    else
      if System.monotonic_time(:millisecond) >= deadline do
        false
      else
        Process.sleep(25)
        eventually_stopped?(pid, deadline)
      end
    end
  end
end
