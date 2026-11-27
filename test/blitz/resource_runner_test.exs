defmodule Blitz.ResourceRunnerTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  alias Blitz.{Error, Resources}
  alias Blitz.TestSupport.CommandGate, as: Gate

  @capacity Resources.detect()
  @group_tools System.find_executable(
                 if :os.type() == {:unix, :darwin}, do: "gtimeout", else: "timeout"
               ) != nil and
                 System.find_executable("kill") != nil and match?({:unix, _}, :os.type())

  @tag skip: @capacity.cpu < 2 or is_nil(@capacity.memory_mib) or @capacity.memory_mib < 256
  test "one memory budget controls overlapping stages" do
    Gate.with_gate(fn gate ->
      commands =
        for label <- ["a", "b"],
            do: %{Gate.command(label, label) | resources: %{cpu: 1, memory_mib: 192, priority: 0}}

      task =
        Gate.run(gate, fn ->
          Blitz.run(Enum.map(commands, &%{commands: [&1]}), budget: [cpu: 2, memory_mib: 256])
        end)

      %{"a" => token} = Gate.starts(gate, ["a"])
      Gate.release(token)
      Gate.completion(gate, "a")
      %{"b" => token} = Gate.starts(gate, ["b"])
      Gate.release(token)
      assert {:ok, [[%{id: "a"}], [%{id: "b"}]]} = Gate.await(task)
    end)
  end

  @tag skip: @capacity.cpu < 2 or is_nil(@capacity.memory_mib) or @capacity.memory_mib < 256
  test "CPU-weighted admission and priority share one budget" do
    Gate.with_gate(fn gate ->
      small = Gate.command("small", "small")

      heavy = %{
        Gate.command("heavy", "heavy")
        | resources: %{cpu: 2, memory_mib: 128, priority: 10}
      }

      task = Gate.run(gate, fn -> Blitz.run([%{commands: [small, heavy]}], budget: [cpu: 2]) end)
      %{"heavy" => token} = Gate.starts(gate, ["heavy"])
      Gate.release(token)
      Gate.completion(gate, "heavy")
      %{"small" => token} = Gate.starts(gate, ["small"])
      Gate.release(token)
      assert {:ok, [[%{id: "small"}, %{id: "heavy"}]]} = Gate.await(task)
    end)
  end

  test "failed project blocks only its own downstream commands by default" do
    capture_io(fn ->
      stages = [
        %{commands: [Gate.command("a", "a1", 3), Gate.command("b", "b1")]},
        %{commands: [Gate.command("a", "a2"), Gate.command("b", "b2")]}
      ]

      assert {:error, %Error{},
              [[%{id: "a", exit_code: 3}, %{id: "b", exit_code: 0}], [%{id: "b", exit_code: 0}]]} =
               Blitz.run(stages, budget: [cpu: 1])
    end)
  end

  test "rejects obsolete worker-count controls and ambiguous stage ids" do
    command = Gate.command("a", "a")
    assert_raise ArgumentError, fn -> Blitz.run([%{commands: [command]}], max_concurrency: 1) end
    assert_raise ArgumentError, fn -> Blitz.run([%{commands: [command], max_concurrency: 1}]) end
    assert_raise ArgumentError, fn -> Blitz.run([%{commands: [command, command]}]) end
  end

  test "inherited Linux CPU mask reaches nested commands" do
    capacity = Resources.detect()

    if capacity.taskset do
      command =
        Blitz.command(
          id: "nested",
          command: "sh",
          args: ["-c", "sh -c 'grep Cpus_allowed_list /proc/self/status'"]
        )

      [[result]] =
        Blitz.run!([%{commands: [command]}],
          budget: [cpu: 1],
          announce?: false,
          emit_output?: false
        )

      assert Resources.affinity_ids(Enum.join(result.output_tail, "\n")) ==
               Enum.take(capacity.ids, 1)
    end
  end

  test "a single command receives spare CPU capacity rather than a fixed one-core slot" do
    capacity = Resources.detect()

    if capacity.taskset && capacity.cpu >= 2 do
      command =
        Blitz.command(
          id: "elastic",
          command: "sh",
          args: ["-c", "grep Cpus_allowed_list /proc/self/status"]
        )

      [[result]] =
        Blitz.run!([%{commands: [command]}],
          budget: [cpu: 2],
          announce?: false,
          emit_output?: false
        )

      assert Resources.affinity_ids(Enum.join(result.output_tail, "\n")) ==
               Enum.take(capacity.ids, 2)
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
  test "deadline terminates a command group and retains streamed output" do
    command =
      Blitz.command(id: "blocked", command: "sh", args: ["-c", "printf 'started\\n'; sleep 30"])

    assert {:error, %Error{}, [[result]]} =
             Blitz.run([%{commands: [command]}],
               timeout: 1_000,
               announce?: false,
               emit_output?: false
             )

    assert result.failure_kind == :timeout
    assert result.exit_code == nil
    assert result.output_tail == ["started"]
  end
end
