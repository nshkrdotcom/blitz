defmodule Blitz.ResourceRunnerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  alias Blitz.{Error, Resources}
  alias Blitz.TestSupport.CommandGate, as: Gate
  alias Blitz.TestSupport.RunnerFixture
  alias Blitz.TestSupport.Fixture

  @group_tools Blitz.Runner.group_tools_available?()

  test "one memory budget controls overlapping stages" do
    Gate.with_gate(fn gate ->
      commands =
        for label <- ["a", "b"],
            do: %{Gate.command(label, label) | resources: %{cpu: 1, memory_mib: 192, priority: 0}}

      task =
        Gate.run(gate, fn ->
          RunnerFixture.run(Enum.map(commands, &%{commands: [&1]}),
            budget: [cpu: 2, memory_mib: 256]
          )
        end)

      %{"a" => token} = Gate.starts(gate, ["a"])
      Gate.release(token)
      Gate.completion(gate, "a")
      %{"b" => token} = Gate.starts(gate, ["b"])
      Gate.release(token)
      assert {:ok, [[%{id: "a"}], [%{id: "b"}]]} = Gate.await(task)
    end)
  end

  test "CPU-weighted admission and priority share one budget" do
    Gate.with_gate(fn gate ->
      small = Gate.command("small", "small")

      heavy = %{
        Gate.command("heavy", "heavy")
        | resources: %{cpu: 2, memory_mib: 128, priority: 10}
      }

      task =
        Gate.run(gate, fn ->
          RunnerFixture.run([%{commands: [small, heavy]}], budget: [cpu: 2])
        end)

      %{"heavy" => token} = Gate.starts(gate, ["heavy"])
      Gate.release(token)
      Gate.completion(gate, "heavy")
      %{"small" => token} = Gate.starts(gate, ["small"])
      Gate.release(token)
      assert {:ok, [[%{id: "small"}, %{id: "heavy"}]]} = Gate.await(task)
    end)
  end

  test "a command declaring more CPUs than the budget is clamped and still runs" do
    command =
      Blitz.command(
        id: "wide",
        command: "sh",
        args: ["-c", "printf 'ok\\n'"],
        resources: [cpu: 16, memory_mib: 64]
      )

    assert {:ok, [[%{id: "wide", exit_code: 0, output_tail: ["ok"]}]]} =
             RunnerFixture.run([%{commands: [command]}],
               budget: [cpu: 1, memory_mib: 256],
               announce?: false,
               emit_output?: false
             )
  end

  test "declared memory demand exceeding the budget reports an admission error" do
    command =
      Blitz.command(
        id: "huge",
        command: "sh",
        args: ["-c", "printf 'never\\n'"],
        resources: [cpu: 1, memory_mib: 512]
      )

    assert {:error, %Error{}, [[result]]} =
             RunnerFixture.run([%{commands: [command]}],
               budget: [cpu: 1, memory_mib: 256],
               announce?: false,
               emit_output?: false
             )

    assert result.failure_kind == :startup_error
    assert result.failure_reason =~ "exceeds budget"
  end

  test "failed project blocks only its own downstream commands by default" do
    capture_io(fn ->
      stages = [
        %{commands: [Gate.command("a", "a1", 3), Gate.command("b", "b1")]},
        %{commands: [Gate.command("a", "a2"), Gate.command("b", "b2")]}
      ]

      assert {:error, %Error{},
              [[%{id: "a", exit_code: 3}, %{id: "b", exit_code: 0}], [%{id: "b", exit_code: 0}]]} =
               RunnerFixture.run(stages, budget: [cpu: 1])
    end)
  end

  test "fail_fast? stops admitting new independent commands after a failure" do
    capture_io(fn ->
      stages = [
        %{commands: [Gate.command("a", "a1", 2), Gate.command("b", "b1")]},
        %{commands: [Gate.command("c", "c1")]}
      ]

      assert {:error, %Error{}, [[%{id: "a", exit_code: 2}], []]} =
               RunnerFixture.run(stages, budget: [cpu: 1], fail_fast?: true)
    end)
  end

  test "rejects obsolete worker-count controls and ambiguous stage ids" do
    command = Gate.command("a", "a")
    assert_raise ArgumentError, fn -> Blitz.run([%{commands: [command]}], max_concurrency: 1) end
    assert_raise ArgumentError, fn -> Blitz.run([%{commands: [command], max_concurrency: 1}]) end
    assert_raise ArgumentError, fn -> Blitz.run([%{commands: [command, command]}]) end
  end

  test "advisory admission preserves the caller's inherited Linux affinity mask" do
    if :os.type() == {:unix, :linux} do
      expected = Resources.affinity_ids(File.read!("/proc/self/status"))

      command =
        Blitz.command(
          id: "advisory",
          command: "sh",
          args: ["-c", "grep Cpus_allowed_list /proc/self/status"]
        )

      [[result]] =
        Blitz.run!([%{commands: [command]}],
          budget: [cpu: 1],
          announce?: false,
          emit_output?: false
        )

      assert Resources.affinity_ids(Enum.join(result.output_tail, "\n")) == expected
    end
  end

  @tag skip: not @group_tools
  test "timeout preserves a real process exit of 124 as an ordinary exit" do
    command = Gate.command("exit124", "exit124", 124)

    assert {:error, %Error{}, [[%{failure_kind: :exit, exit_code: 124}]]} =
             Blitz.run([%{commands: [command]}],
               timeout: 5_000,
               announce?: false,
               emit_output?: false
             )
  end

  @tag skip: not @group_tools
  test "a real process deadline returns only after its guardian has cleaned up" do
    owner = self()
    command = Blitz.command(id: "deadline", command: "sh", args: ["-c", "sleep 30"])

    assert %{failure_kind: :timeout, exit_code: nil} =
             Blitz.ProcessExecution.run(command, timeout: 100, lifecycle_sink: owner)

    assert_received {:blitz_process, :started, %{worker: ^owner, guard: guard}}
    assert_received {:blitz_process, :cleaned, %{worker: ^owner}}
    refute Process.alive?(guard)
  end

  @tag skip: not @group_tools
  test "canceling a ready process group kills descendants and preserves streamed output" do
    root = Fixture.temporary!("descendant")
    pid_file = Path.join(root, "child.pid")
    output_path = Path.join(root, "output.log")
    owner = self()

    command =
      Blitz.command(
        id: "blocked",
        command: "sh",
        args: [
          "-c",
          "sleep 30 & printf '%s\\n' \"$!\" > \"$1\"; printf 'started\\n'; wait",
          "fixture",
          pid_file,
          "started"
        ],
        output_path: output_path
      )

    Gate.with_gate(fn {relay, _device} = gate ->
      {worker, monitor} =
        spawn_monitor(fn ->
          Process.group_leader(self(), relay)

          Blitz.ProcessExecution.run(command,
            announce?: true,
            emit_output?: true,
            lifecycle_sink: owner
          )
        end)

      try do
        {"started", token} = Gate.start(gate, ["started"])
        assert_receive {:blitz_process, :started, %{worker: ^worker, guard: guard}}, 30_000
        guard_monitor = Process.monitor(guard)
        grandchild_pid = pid_file |> File.read!() |> String.trim()
        assert grandchild_pid =~ ~r/^\d+$/
        Gate.release(token)
        Process.exit(worker, :kill)
        assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 30_000
        assert_receive {:blitz_process, :cleaned, %{worker: ^worker, reason: :owner_down}}, 30_000
        assert_receive {:DOWN, ^guard_monitor, :process, ^guard, :normal}, 30_000
        assert Gate.output(gate) =~ "blocked | started\n"
        assert File.read!(output_path) == "started\n"

        {status, code} =
          System.cmd("ps", ["-o", "stat=", "-p", grandchild_pid], stderr_to_stdout: true)

        # A dead child can briefly remain as an unreaped zombie; it cannot run.
        assert code != 0 or String.starts_with?(String.trim(status), "Z")
      after
        if Process.alive?(worker), do: Process.exit(worker, :kill)
      end
    end)
  end
end
