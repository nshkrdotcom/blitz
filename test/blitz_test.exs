defmodule BlitzTest do
  use ExUnit.Case, async: true

  alias Blitz.TestSupport.Fixture

  setup context do
    Fixture.setup_dir(context)
  end

  import ExUnit.CaptureIO

  alias Blitz.{Command, Error, OutputBuffer, Result}
  alias Blitz.TestSupport.CommandGate, as: Gate

  @capacity Blitz.Resources.detect()
  @group_tools Blitz.ProcessExecution.group_tools_available?()

  @tag :scheduler_regression
  @tag skip: @capacity.cpu < 2 or is_nil(@capacity.memory_mib) or @capacity.memory_mib < 256
  test "runs commands in parallel and preserves input result order" do
    Gate.with_gate(fn gate ->
      commands = [Gate.command("slow", "slow"), Gate.command("fast", "fast")]
      task = Gate.run(gate, fn -> Blitz.run([%{commands: commands}], budget: [cpu: 2]) end)

      %{"slow" => slow, "fast" => fast} = Gate.starts(gate, ["slow", "fast"])
      Gate.release(fast)
      Gate.completion(gate, "fast")
      Gate.release(slow)

      assert {:ok, [[slow_result, fast_result]]} = Gate.await(task)
      assert Enum.map([slow_result, fast_result], & &1.id) == ["slow", "fast"]
      assert slow_result.exit_code == 0
      assert fast_result.exit_code == 0
      assert Gate.output(gate) =~ "slow | slow"
      assert Gate.output(gate) =~ "fast | fast"
    end)
  end

  test "command gate reports completion instead of waiting for absent output" do
    Gate.with_gate(fn gate ->
      task = Gate.run(gate, fn -> :done end)

      assert_raise ExUnit.AssertionError,
                   ~r/invocation finished before expected command event/,
                   fn ->
                     Gate.starts(gate, ["missing"])
                   end

      assert Gate.await(task) == :done
    end)
  end

  test "can retain output tails without emitting child output" do
    command =
      Command.new(
        id: "quiet",
        command: "sh",
        args: ["-c", "printf 'retained\n'"]
      )

    output =
      capture_io(fn ->
        assert {:ok, [[result]]} =
                 Blitz.run([%{commands: [command]}], announce?: false, emit_output?: false)

        assert result.output_tail == ["retained"]
      end)

    assert output == ""
  end

  @tag :private_dir
  test "can retain complete child output in a durable command log", %{tmp_dir: root} do
    output_path = Path.join(root, "nested/command.log")

    command =
      Command.new(
        id: "durable",
        command: "sh",
        args: ["-c", "printf 'stdout\n'; printf 'stderr\n' >&2"],
        output_path: output_path
      )

    emitted =
      capture_io(fn ->
        assert {:ok, [[result]]} =
                 Blitz.run([%{commands: [command]}], announce?: false, emit_output?: false)

        assert result.output_path == output_path
        assert result.output_tail == ["stdout", "stderr"]
      end)

    assert emitted == ""
    assert File.read!(output_path) == "stdout\nstderr\n"
  end

  test "returns a structured error when commands fail" do
    shell = System.find_executable("sh")
    cwd = System.tmp_dir!()

    commands = [
      Blitz.command(
        id: "ok",
        command: shell,
        args: ["-c", "printf 'ok\n'"]
      ),
      Blitz.command(
        id: "boom",
        command: shell,
        args: ["-c", "printf 'first\nsecond\n'; exit 3"],
        cd: cwd
      )
    ]

    capture_io(fn ->
      assert {:error, %Error{} = error, _grouped} =
               Blitz.run([%{commands: commands}], budget: [cpu: 2])

      assert [failure] = error.failures
      assert failure.id == "boom"
      assert failure.command == shell
      assert failure.cd == cwd
      assert failure.exit_code == 3
      assert failure.failure_kind == :exit
      assert failure.duration_ms >= 0
      assert failure.output_tail == ["first", "second"]

      message = Exception.message(error)
      assert message =~ "parallel command run failed:"
      assert message =~ "\n\n  boom\n"
      assert message =~ "exit: 3"
      assert message =~ "cwd: #{cwd}"
      assert message =~ "cmd: #{shell}"
      assert message =~ "duration: "
      assert message =~ "output tail:"
      assert message =~ "first"
      assert message =~ "second"
    end)
  end

  test "raises on failure in bang variant" do
    shell = System.find_executable("sh")

    command =
      Blitz.command(
        id: "boom",
        command: shell,
        args: ["-c", "exit 4"]
      )

    error =
      assert_raise Error, fn ->
        capture_io(fn -> Blitz.run!([%{commands: [command]}]) end)
      end

    assert Exception.message(error) =~ "parallel command run failed:"
    assert Exception.message(error) =~ "exit: 4"
    assert Exception.message(error) =~ "cmd: #{shell}"
  end

  test "keeps only a bounded output tail for failures" do
    shell = System.find_executable("sh")

    command =
      Blitz.command(
        id: "tail",
        command: shell,
        args: [
          "-c",
          ~S"""
          n=1
          while [ "$n" -le 60 ]; do printf 'line %s\n' "$n"; n=$((n+1)); done
          exit 9
          """
        ]
      )

    capture_io(fn ->
      assert {:error, %Error{} = error, _grouped} =
               Blitz.run([%{commands: [command]}], announce?: false)

      assert [failure] = error.failures
      assert failure.failure_kind == :exit
      assert failure.exit_code == 9
      assert length(failure.output_tail) == 50
      assert hd(failure.output_tail) == "line 11"
      assert List.last(failure.output_tail) == "line 60"

      message = Exception.message(error)
      refute message =~ "line 10"
      assert message =~ "line 11"
      assert message =~ "line 60"
    end)
  end

  describe "resource-aware pipeline" do
    @describetag :scheduler_regression

    @tag skip: @capacity.cpu < 2 or is_nil(@capacity.memory_mib) or @capacity.memory_mib < 256
    test "starts a later stage's command before an earlier stage fully completes" do
      Gate.with_gate(fn gate ->
        task = Gate.run(gate, fn -> Blitz.run(overlapping_stages(), budget: [cpu: 2]) end)
        complete_overlap(gate)

        assert {:ok, [[a1, b1], [a2]]} = Gate.await(task)
        assert Enum.map([a1, b1, a2], & &1.id) == ["a", "b", "a"]
        assert Enum.all?([a1, b1, a2], &(&1.exit_code == 0))
      end)
    end

    test "never starts a command before its same-id upstream command ends" do
      Gate.with_gate(fn gate ->
        stages = [
          %{commands: [Gate.command("a", "a1")]},
          %{commands: [Gate.command("a", "a2")]}
        ]

        task = Gate.run(gate, fn -> Blitz.run(stages) end)
        %{"a1" => a1} = Gate.starts(gate, ["a1"])
        Gate.release(a1)
        Gate.completion(gate, "a")
        %{"a2" => a2} = Gate.starts(gate, ["a2"])
        Gate.release(a2)

        assert {:ok, [[%{id: "a"}], [%{id: "a"}]]} = Gate.await(task)
      end)
    end

    test "enforces one aggregate concurrency bound across overlapping stages" do
      Gate.with_gate(fn gate ->
        task = Gate.run(gate, fn -> Blitz.run(overlapping_stages(), budget: [cpu: 1]) end)
        %{"a1" => a1} = Gate.starts(gate, ["a1"])
        Gate.release(a1)
        Gate.completion(gate, "a")

        # Neither independent command may launch until the other completes.
        {first, token} = Gate.start(gate, ["b1", "a2"])
        Gate.release(token)
        Gate.completion(gate, if(first == "b1", do: "b", else: "a"))
        {_second, token} = Gate.start(gate, ["b1", "a2"] -- [first])
        Gate.release(token)

        assert {:ok, [[%{id: "a"}, %{id: "b"}], [%{id: "a"}]]} = Gate.await(task)
      end)
    end

    test "a failure blocks same-id downstream commands and stops new launches" do
      Gate.with_gate(fn gate ->
        stages = [
          %{
            commands: [Gate.command("a", "a1", 3), Gate.command("b", "b1")]
          },
          %{
            commands: [Gate.command("a", "a2"), Gate.command("b", "b2")]
          }
        ]

        task = Gate.run(gate, fn -> Blitz.run(stages, budget: [cpu: 1], fail_fast?: true) end)
        %{"a1" => a1} = Gate.starts(gate, ["a1"])
        Gate.release(a1)
        Gate.completion(gate, "a")

        assert {:error, %Error{} = error, [[result], []]} = Gate.await(task)
        assert [%{id: "a", exit_code: 3}] = error.failures
        assert result.id == "a"
        refute Gate.output(gate) =~ "==> b:"
        refute Gate.output(gate) =~ " a2\n"
      end)
    end

    @tag skip: @capacity.cpu < 2 or is_nil(@capacity.memory_mib) or @capacity.memory_mib < 256
    test "a failure allows already launched workers to finish" do
      Gate.with_gate(fn gate ->
        stages = [
          %{
            commands: [Gate.command("a", "a1", 3), Gate.command("b", "b1")]
          },
          %{commands: [Gate.command("a", "a2")]}
        ]

        task = Gate.run(gate, fn -> Blitz.run(stages, budget: [cpu: 2], fail_fast?: true) end)
        %{"a1" => a1, "b1" => b1} = Gate.starts(gate, ["a1", "b1"])
        Gate.release(a1)
        Gate.completion(gate, "a")
        Gate.release(b1)

        assert {:error, %Error{} = error, [[failed, finished], []]} = Gate.await(task)
        assert [%{id: "a", exit_code: 3}] = error.failures
        assert failed.id == "a"
        assert finished.id == "b"
        assert finished.exit_code == 0
      end)
    end

    @tag skip: @capacity.cpu < 2 or is_nil(@capacity.memory_mib) or @capacity.memory_mib < 256
    test "announces overlapping starts before earlier-stage completions" do
      Gate.with_gate(fn gate ->
        task = Gate.run(gate, fn -> Blitz.run(overlapping_stages(), budget: [cpu: 2]) end)
        complete_overlap(gate)
        assert {:ok, _results} = Gate.await(task)

        output = Gate.output(gate)
        starts = :binary.matches(output, "==> ")
        {first_completion, _length} = :binary.match(output, "<== ")
        {stage2_start, _length} = :binary.match(output, " a2\n")
        {b1_completion, _length} = :binary.match(output, "<== b:")

        assert length(starts) == 3

        assert starts
               |> Enum.take(2)
               |> Enum.all?(fn {offset, _} -> offset < first_completion end)

        assert stage2_start < b1_completion
      end)
    end

    test "run! returns per-stage results on success and raises on failure" do
      stages = [%{commands: [Gate.command("a", "a1")]}]

      capture_io(fn ->
        assert [[%Result{id: "a", exit_code: 0}]] = Blitz.run!(stages)
      end)

      failing = [%{commands: [Gate.command("a", "a2", 7)]}]

      error =
        assert_raise Error, fn ->
          capture_io(fn -> Blitz.run!(failing) end)
        end

      assert Exception.message(error) =~ "exit: 7"
    end
  end

  defp overlapping_stages do
    [
      %{
        commands: [Gate.command("a", "a1"), Gate.command("b", "b1")]
      },
      %{commands: [Gate.command("a", "a2")]}
    ]
  end

  defp complete_overlap(gate) do
    %{"a1" => a1, "b1" => b1} = Gate.starts(gate, ["a1", "b1"])
    Gate.release(a1)
    Gate.completion(gate, "a")
    %{"a2" => a2} = Gate.starts(gate, ["a2"])
    Gate.release(a2)
    Gate.completion(gate, "a")
    Gate.release(b1)
  end

  @tag :scheduler_regression
  @tag skip: not @group_tools
  test "reports timed out workers distinctly from command exits" do
    assert {:error, %Error{} = error, [[failure]]} =
             Blitz.run([%{commands: [deadline_command()]}],
               timeout: 250,
               announce?: false,
               emit_output?: false
             )

    assert failure.failure_kind == :timeout
    assert failure.exit_code == nil
    assert failure.output_tail == ["ready"]
    assert Exception.message(error) =~ "reason: timeout after 250ms"
  end

  @tag :scheduler_regression
  @tag skip: not @group_tools
  test "reports staged worker timeouts without launching pending commands" do
    stages = [%{commands: [deadline_command()]}, %{commands: [Gate.command("a", "a2")]}]

    assert {:error, %Error{} = error, [[result], []]} =
             Blitz.run(stages, timeout: 250, announce?: false, emit_output?: false)

    assert [%{id: "a", failure_kind: :timeout, exit_code: nil}] = error.failures
    assert result.failure_kind == :timeout
    assert result.output_tail == ["ready"]
  end

  defp deadline_command do
    Blitz.command(id: "a", command: "sh", args: ["-c", ~S|printf 'ready\n'; kill -STOP "$$"|])
  end

  @tag :scheduler_regression
  test "retains captured output after a worker is killed for a timeout" do
    table = :ets.new(:timeout_tail, [:set, :public])
    parent = self()

    task =
      Task.async(fn ->
        "blocked"
        |> OutputBuffer.new(emit_output?: false, tail_store: table, tail_store_key: 0)
        |> OutputBuffer.emit("starting\n")

        send(parent, :tail_stored)

        receive do
          :release -> :ok
        end
      end)

    # Establish that the tail was stored before killing the worker. No
    # subprocess is required to produce output within a real-time deadline.
    assert_receive :tail_stored, 30_000
    assert Task.shutdown(task, :brutal_kill) == nil
    refute Process.alive?(task.pid)
    tail = OutputBuffer.tail_from_store(table, 0)
    assert tail == ["starting"]

    failure = Result.timeout(Gate.command("blocked", "blocked"), 0, tail, 50)
    assert failure.output_tail == ["starting"]
    assert Exception.message(Error.new([failure])) =~ "starting"
  end
end
