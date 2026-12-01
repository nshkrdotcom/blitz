defmodule Blitz.ProcessExecutionTest do
  use ExUnit.Case, async: true

  alias Blitz.TestSupport.CommandGate, as: Gate

  @opts [announce?: false, emit_output?: false, budget: [cpu: 1]]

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
    assert byte_size(line) < 16500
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

    on_exit(fn -> cleanup_pid(pidfile) end)
    assert {:ok, [[%{exit_code: 0}]]} = Blitz.run([%{commands: [command]}], @opts)
    assert_stopped(pidfile)
  end

  @tag :tmp_dir
  test "invocation death cleans the child group even while output is blocked", %{tmp_dir: root} do
    pidfile = Path.join(root, "pid")
    on_exit(fn -> cleanup_pid(pidfile) end)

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
    on_exit(fn -> cleanup_pid(pidfile) end)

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

  defp assert_stopped(path) do
    pid = path |> File.read!() |> String.trim()
    assert pid =~ ~r/^\d+$/
    assert eventually_stopped?(pid, System.monotonic_time(:millisecond) + 10_000)
  end

  defp eventually_stopped?(pid, deadline) do
    if stopped?(pid) do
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

  defp stopped?(pid) do
    case File.read("/proc/#{pid}/stat") do
      {:ok, stat} ->
        Regex.match?(~r/\) Z /, stat)

      _ ->
        match?({_, code} when code != 0, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
    end
  end

  defp cleanup_pid(path) do
    case File.read(path) do
      {:ok, pid} ->
        pid = String.trim(pid)
        if not stopped?(pid), do: System.cmd("kill", ["-KILL", pid], stderr_to_stdout: true)

      _ ->
        :ok
    end
  end
end
