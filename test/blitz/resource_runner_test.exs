defmodule Blitz.ResourceRunnerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  alias Blitz.{Error, Resources}
  alias Blitz.TestSupport.CommandGate, as: Gate

  @capacity Resources.detect()
  @group_tools Blitz.ProcessExecution.group_tools_available?()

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

  test "a command declaring more CPUs than the budget is clamped and still runs" do
    command =
      Blitz.command(
        id: "wide",
        command: "sh",
        args: ["-c", "printf 'ok\\n'"],
        resources: [cpu: 16, memory_mib: 64]
      )

    assert {:ok, [[%{id: "wide", exit_code: 0, output_tail: ["ok"]}]]} =
             Blitz.run([%{commands: [command]}],
               budget: [cpu: 1, memory_mib: 256],
               announce?: false,
               emit_output?: false
             )
  end

  @tag skip: is_nil(@capacity.memory_mib)
  test "declared memory demand exceeding the budget reports an admission error" do
    command =
      Blitz.command(
        id: "huge",
        command: "sh",
        args: ["-c", "printf 'never\\n'"],
        resources: [cpu: 1, memory_mib: 512]
      )

    assert {:error, %Error{}, [[result]]} =
             Blitz.run([%{commands: [command]}],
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
               Blitz.run(stages, budget: [cpu: 1])
    end)
  end

  test "fail_fast? stops admitting new independent commands after a failure" do
    capture_io(fn ->
      stages = [
        %{commands: [Gate.command("a", "a1", 2), Gate.command("b", "b1")]},
        %{commands: [Gate.command("c", "c1")]}
      ]

      assert {:error, %Error{}, [[%{id: "a", exit_code: 2}], []]} =
               Blitz.run(stages, budget: [cpu: 1], fail_fast?: true)
    end)
  end

  test "ready observation is handed off only to an immediate launch" do
    parent = self()
    commands = [Gate.command("first", "first"), Gate.command("second", "second")]

    policy = %{
      skip: fn _, command ->
        send(parent, {:observed, command.id})
        {:run, {:observation, command.id}}
      end,
      run: fn _, command, prepared, execute, _exclusive? ->
        send(parent, {:prepared, command.id, prepared, self()})

        if command.id == "first" do
          receive do
            :release -> :ok
          after
            30_000 -> raise "test synchronization expired"
          end
        end

        execute.()
      end
    }

    invocation =
      Task.async(fn ->
        Blitz.Runner.run(
          [%{commands: commands}],
          [budget: [cpu: 1], announce?: false, emit_output?: false],
          policy
        )
      end)

    assert_receive {:observed, "first"}, 30_000
    assert_receive {:prepared, "first", {:observation, "first"}, worker}, 30_000
    assert_receive {:observed, "second"}, 30_000
    send(worker, :release)
    assert_receive {:prepared, "second", nil, _}, 30_000
    assert {:ok, [[%{id: "first"}, %{id: "second"}]]} = Gate.await(invocation)
  end

  @tag skip: @capacity.cpu < 2 or is_nil(@capacity.memory_mib) or @capacity.memory_mib < 384
  test "a deferred writer drains active work and retries without completing its predecessor" do
    parent = self()
    active = :ets.new(:exclusive_retry_test, [:set, :public])

    commands = [
      Gate.command("reader", "reader"),
      Gate.command("writer", "writer"),
      Gate.command("later", "later")
    ]

    policy = %{
      skip: fn _, _ -> :run end,
      run: fn
        0, %{id: "reader"}, _, execute, false ->
          :ets.insert(active, {:reader, true})
          send(parent, {:reader_ready, self()})

          receive do
            :release -> :ok
          after
            30_000 -> raise "reader synchronization expired"
          end

          result = execute.()
          :ets.delete(active, :reader)
          result

        0, %{id: "writer"}, _, _execute, false ->
          send(parent, {:first_writer, self()})

          receive do
            :defer -> :exclusive
          after
            30_000 -> raise "writer synchronization expired"
          end

        0, %{id: "writer"}, nil, execute, true ->
          assert :ets.lookup(active, :reader) == []
          assert :ets.lookup(active, :later) == []
          :ets.insert(active, {:exclusive_writer, true})
          send(parent, :exclusive_writer)
          result = execute.()
          :ets.delete(active, :exclusive_writer)
          :ets.insert(active, {:writer_finished, true})
          result

        0, %{id: "later"}, _, execute, false ->
          :ets.insert(active, {:later, true})
          assert :ets.lookup(active, :exclusive_writer) == []
          result = execute.()
          :ets.delete(active, :later)
          result

        1, %{id: "writer"}, _, execute, false ->
          assert :ets.lookup(active, :writer_finished) == [{:writer_finished, true}]
          execute.()
      end
    }

    invocation =
      Task.async(fn ->
        Blitz.Runner.run(
          [
            %{commands: commands},
            %{commands: [Gate.command("writer", "successor")]}
          ],
          [budget: [cpu: 2, memory_mib: 384], announce?: false, emit_output?: false],
          policy
        )
      end)

    assert_receive {:reader_ready, reader}, 30_000
    assert_receive {:first_writer, writer}, 30_000
    writer_ref = Process.monitor(writer)
    send(writer, :defer)
    assert_receive {:DOWN, ^writer_ref, :process, ^writer, writer_reason}, 30_000
    assert writer_reason == :normal
    assert :ets.lookup(active, :reader) == [{:reader, true}]
    send(reader, :release)
    assert_receive :exclusive_writer, 30_000

    assert {:ok,
            [
              [%{id: "reader"}, %{id: "writer"}, %{id: "later"}],
              [%{id: "writer", output_tail: ["successor"]}]
            ]} = Gate.await(invocation)
  end

  test "a verified skip does not require a viable command resource reservation" do
    command = Blitz.command(id: "skip", command: "not-needed", resources: [memory_mib: 512])

    policy = %{
      skip: fn _, _ -> {:skip, "already passed", %{covered?: true}} end,
      run: fn _, _, _, _, _ -> flunk("a proven skip must not launch") end
    }

    assert {:ok, [[{:skip, "already passed", %{covered?: true}}]]} =
             Blitz.Runner.run(
               [%{commands: [command]}],
               [budget: [cpu: 1, memory_mib: 1], announce?: false, emit_output?: false],
               policy
             )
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
  @tag :slow
  test "deadline terminates a command group including descendants and retains streamed output" do
    Gate.with_blocked_command(fn child, listener ->
      command =
        Blitz.command(
          id: "blocked",
          command: "sh",
          args: ["-c", ~S|"$@" & wait|, "sh", child.command | child.args]
        )

      invocation =
        Task.async(fn ->
          Blitz.run([%{commands: [command]}],
            timeout: 5_000,
            announce?: false,
            emit_output?: false
          )
        end)

      # The descendant holds this socket until killed; the test never signals
      # a numeric PID or waits for a zombie to be reaped. A lost deadline or
      # surviving descendant fails via the deadlock watchdog.
      Gate.with_connection(listener, fn socket ->
        assert {:error, %Error{}, [[result]]} = Gate.await(invocation)
        assert result.failure_kind == :timeout
        assert result.exit_code == nil
        assert "ready" in result.output_tail
        assert {:error, reason} = :gen_tcp.recv(socket, 0, 30_000)
        assert reason in [:closed, :econnreset]
      end)
    end)
  end
end
