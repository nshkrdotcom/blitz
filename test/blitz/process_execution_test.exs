defmodule Blitz.ProcessExecutionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  alias Blitz.{Command, ProcessExecution}
  alias Blitz.TestSupport.Fixture

  defp temporary, do: Fixture.temporary!("process")

  test "raw mix resolves the requested PATH executable without an Elixir substitution" do
    root = temporary()
    mix = Path.join(root, "mix")
    File.write!(mix, "#!/bin/sh\nprintf '\\033[31mcustom-mix:%s\\033[0m\\n' \"$1\"\n")
    File.chmod!(mix, 0o755)
    command = Command.new(id: "wrapper", command: "mix", args: ["chosen"], env: [{"PATH", root}])

    output =
      capture_io(fn ->
        result = ProcessExecution.run(command, emit_output?: true, announce?: false)
        assert result.exit_code == 0
        assert result.output_tail == ["\e[31mcustom-mix:chosen\e[0m"]
        assert result.command == "mix"
        assert result.args == ["chosen"]
      end)

    assert output == "wrapper | \e[31mcustom-mix:chosen\e[0m\n"
  end

  test "absolute custom Mix wrapper and exact argv are independent of display options" do
    root = temporary()
    mix = Path.join(root, "mix")
    File.write!(mix, "#!/bin/sh\nprintf '<%s>\\n' \"$@\"\n")
    File.chmod!(mix, 0o755)
    command = Command.new(id: "absolute", command: mix, args: ["--no-color", "with space", "--"])

    for emit? <- [false, true] do
      capture_io(fn ->
        result = ProcessExecution.run(command, emit_output?: emit?, announce?: false)
        assert result.exit_code == 0
        assert result.output_tail == ["<--no-color>", "<with space>", "<-->"]
        assert result.command == mix
      end)
    end
  end

  test "startup failure closes its durable output file and leaves an actual structured error" do
    root = temporary()
    path = Path.join(root, "output.log")

    command =
      Command.new(id: "missing", command: Path.join(root, "does-not-exist"), output_path: path)

    result = ProcessExecution.run(command)
    assert result.failure_kind == :startup_error
    assert result.exit_code == nil
    assert result.failure_reason =~ "executable unavailable"
    assert File.read!(path) == ""
    assert :ok = File.rename(path, path <> ".closed")
  end

  test "relative executable uses command cwd and explicitly unset PATH never borrows a tool" do
    root = temporary()
    path = Path.join(root, "relative-tool")
    File.write!(path, "#!/bin/sh\nprintf 'relative\\n'\n")
    File.chmod!(path, 0o755)
    relative = Command.new(id: "relative", command: "./relative-tool", cd: root)
    assert ProcessExecution.resolve_executable(relative.command, relative) == path
    unset = Command.new(id: "unset", command: "sh", env: [{"PATH", nil}])
    assert ProcessExecution.resolve_executable(unset.command, unset) == nil
    assert ProcessExecution.run(unset).failure_kind == :startup_error
  end

  test "process-group guardian acknowledges cleanup and exits before a normal result returns" do
    if ProcessExecution.supported?() do
      owner = self()
      command = Command.new(id: "guard", command: "sh", args: ["-c", "exit 0"])
      result = ProcessExecution.run(command, lifecycle_sink: owner)
      assert result.exit_code == 0
      assert_receive {:blitz_process, :started, %{guard: guard, worker: ^owner}}, 30_000
      assert_receive {:blitz_process, :cleaned, %{worker: ^owner, reason: :finished}}, 30_000
      refute Process.alive?(guard)
    end
  end

  test "worker death still drives the independently monitored process-group cleanup" do
    if ProcessExecution.supported?() do
      owner = self()
      command = Command.new(id: "owner", command: "sh", args: ["-c", "sleep 30"])

      {worker, monitor} =
        spawn_monitor(fn -> ProcessExecution.run(command, lifecycle_sink: owner) end)

      assert_receive {:blitz_process, :started, %{worker: ^worker, guard: guard}}, 30_000
      guard_monitor = Process.monitor(guard)
      Process.exit(worker, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 30_000
      assert_receive {:blitz_process, :cleaned, %{worker: ^worker, reason: :owner_down}}, 30_000
      assert_receive {:DOWN, ^guard_monitor, :process, ^guard, :normal}, 30_000
    end
  end

  test "large multi-chunk output remains byte exact through the acknowledged guardian" do
    root = temporary()
    log = Path.join(root, "stream.log")

    command =
      Command.new(
        id: "stream",
        command: "sh",
        args: [
          "-c",
          "i=1; while [ \"$i\" -le 20000 ]; do printf '%s\\n' \"$i\"; i=$((i+1)); done"
        ],
        output_path: log
      )

    result = ProcessExecution.run(command)
    assert result.exit_code == 0
    assert File.read!(log) == Enum.map_join(1..20_000, "", &"#{&1}\n")
    assert result.output_tail == Enum.map(19_951..20_000, &to_string/1)
  end

  test "Runner waits for group cleanup after a worker or coordinator is brutally killed" do
    if ProcessExecution.supported?() do
      for target <- [:worker, :coordinator] do
        owner = self()

        command =
          Command.new(
            id: "cleanup",
            command: "sh",
            args: ["-c", "sleep 30"],
            resources: [memory_mib: 1]
          )

        task =
          Task.async(fn ->
            try do
              Blitz.Runner.run_with_adapter(
                [%{commands: [command]}],
                [announce?: false, emit_output?: false],
                nil,
                %{},
                event_sink: owner,
                executor: fn command, options ->
                  options =
                    options
                    |> Map.put(:group, ProcessExecution.group_tools())
                    |> Map.put(:lifecycle_sink, owner)

                  ProcessExecution.run(command, options)
                end
              )
            catch
              :exit, reason -> {:coordinator_failed, reason}
            end
          end)

        assert_receive {:blitz_event, :run_started, %{scheduler: scheduler}}, 30_000
        assert_receive {:blitz_process, :started, %{worker: worker, guard: guard}}, 30_000
        Process.exit(if(target == :worker, do: worker, else: scheduler), :kill)
        result = Task.await(task, 30_000)

        assert match?({:error, _, [[%{failure_kind: :worker_crash}]], _}, result) or
                 match?({:coordinator_failed, _}, result)

        refute Process.alive?(worker)
        refute Process.alive?(guard)
        assert_receive {:blitz_process, :cleaned, %{worker: ^worker}}, 30_000
      end
    end
  end
end

defmodule Blitz.ProcessCapabilityCacheTest do
  use ExUnit.Case, async: false

  alias Blitz.ProcessExecution
  alias Blitz.TestSupport.Fixture

  # This test deliberately replaces the process-wide capability cache entry.
  test "capability cache is bounded by path and executable stat identity" do
    root = Fixture.temporary!("tool-cache")
    key = {ProcessExecution, :group_tools}
    previous = :persistent_term.get(key, :absent)

    on_exit(fn ->
      if previous == :absent,
        do: :persistent_term.erase(key),
        else: :persistent_term.put(key, previous)
    end)

    timeout = Path.join(root, "timeout")
    kill = Path.join(root, "kill")
    replacement = Path.join(root, "other-timeout")
    Enum.each([timeout, kill, replacement], &File.write!(&1, "tool"))
    owner = self()

    probe = fn path ->
      send(owner, {:probe, path})
      true
    end

    expected = {timeout, kill}
    assert ProcessExecution.group_tools_for(timeout, kill, {:unix, :linux}, probe) == expected
    assert_receive {:probe, ^timeout}
    assert ProcessExecution.group_tools_for(timeout, kill, {:unix, :linux}, probe) == expected
    refute_received {:probe, _}
    File.write!(timeout, "replacement-size")
    assert ProcessExecution.group_tools_for(timeout, kill, {:unix, :linux}, probe) == expected
    assert_receive {:probe, ^timeout}

    assert ProcessExecution.group_tools_for(replacement, kill, {:unix, :linux}, probe) ==
             {replacement, kill}

    assert_receive {:probe, ^replacement}
  end
end
