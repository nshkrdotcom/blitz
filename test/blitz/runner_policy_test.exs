defmodule Blitz.RunnerPolicyTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  alias Blitz.{Command, OutputBuffer, Result, Runner}

  defp command(id, resources \\ []),
    do: Command.new(id: id, command: "fixture", resources: resources)

  defp start_fixture(opts \\ []) do
    owner = self()
    platform = Keyword.get(opts, :platform, {:unix, :linux})

    fixture =
      start_supervised!(
        {Agent,
         fn ->
           %{
             now: 0,
             headroom: Keyword.get(opts, :headroom, 3000),
             cpu: Keyword.get(opts, :cpu, 2000),
             probes: 0,
             pressure_probes: 0,
             block_probe?: false
           }
         end},
        id: make_ref()
      )

    clock = fn -> Agent.get(fixture, & &1.now) end

    provider = %{
      detect: fn ceilings ->
        value = Agent.get(fixture, & &1)
        explicit_cpu = if ceilings[:cpu], do: ceilings[:cpu] * 1000
        nominal = min(value.cpu, explicit_cpu || value.cpu)

        %{
          cpu_millicpus: nominal,
          detected_cpu_millicpus: value.cpu,
          explicit_cpu_millicpus: explicit_cpu,
          explicit_memory_mib: ceilings[:memory_mib],
          physical_memory_mib: 10_000,
          usable_physical_memory_mib: 8500,
          initial_sample: nil,
          platform: platform
        }
      end,
      sample: fn _budget, _opts ->
        if Agent.get(fixture, & &1.block_probe?) do
          send(owner, {:resource_probe, self()})

          receive do
            :release_probe -> :ok
          end
        end

        Agent.get_and_update(fixture, fn value ->
          sample =
            if is_integer(value.headroom),
              do: %{
                status: :ok,
                headroom_mib: value.headroom,
                scope: :fixture,
                observed_at: value.now,
                id: value.probes
              },
              else: %{
                status: :unknown,
                required?: value.headroom == :required,
                reason: :fixture_unknown
              }

          {sample, %{value | probes: value.probes + 1}}
        end)
      end,
      elastic_sample: fn _budget ->
        Agent.get_and_update(fixture, fn value ->
          {%{
             status: :ok,
             observed_at: value.now,
             scope: :fixture,
             kind: :cgroup,
             capacity_millicpus: value.cpu,
             cpu: %{usage_usec: value.now * 100},
             pressure: %{
               cpu: %{some: 0, full: nil},
               memory: %{some: 0, full: 0},
               io: %{some: 0, full: 0}
             },
             events: %{},
             throttling: %{}
           }, %{value | pressure_probes: value.pressure_probes + 1}}
        end)
      end
    }

    {fixture, provider, clock}
  end

  defp execute(owner) do
    fn command, _options ->
      send(owner, {:started, command.id, self()})

      receive do
        {:finish, status} -> Result.from_command(command, status, 5, [])
      end
    end
  end

  defp launch(stages, provider, clock, options \\ []) do
    owner = self()

    Task.async(fn ->
      Runner.run(
        stages,
        Keyword.merge([announce?: false, emit_output?: false], options),
        provider: provider,
        clock: clock,
        event_sink: owner,
        executor: execute(owner)
      )
    end)
  end

  defp tick(fixture, scheduler, now, headroom) do
    Agent.update(fixture, &%{&1 | now: now, headroom: headroom})
    send(scheduler, :blitz_tick)
  end

  test "fractional capacity uses mCPU and preserves stable priority with first-fit backfill" do
    {_fixture, provider, clock} = start_fixture(cpu: 1900)

    stages = [
      %{
        commands: [
          command("large", cpu: 2, priority: 1),
          command("small1", cpu: 1),
          command("small2", cpu: 1)
        ]
      }
    ]

    task = launch(stages, provider, clock)
    assert_receive {:started, "large", large}, 30_000
    send(large, {:finish, 0})
    assert_receive {:started, "small1", first}, 30_000
    send(first, {:finish, 0})
    assert_receive {:started, "small2", second}, 30_000
    send(second, {:finish, 0})
    assert {:ok, [[_, _, _]]} = Task.await(task, 30_000)
    assert_receive {:blitz_event, :run_finished, %{max_weight: 1900}}, 30_000
  end

  test "a ready successor competes with queued work by priority across empty stages" do
    {_fixture, provider, clock} = start_fixture(cpu: 1000)

    stages = [
      %{commands: [command("a", priority: 1), command("b")]},
      %{commands: []},
      %{commands: [command("a", priority: 2)]}
    ]

    task = launch(stages, provider, clock)
    assert_receive {:started, "a", first}, 30_000
    send(first, {:finish, 0})
    assert_receive {:started, id, second}, 30_000
    assert id == "a"
    send(second, {:finish, 0})
    assert_receive {:started, "b", last}, 30_000
    send(last, {:finish, 0})
    assert {:ok, [[%{id: "a"}, %{id: "b"}], [], [%{id: "a"}]]} = Task.await(task, 30_000)
  end

  test "collect-all blocks an entire failed chain without losing independent successors" do
    {_fixture, provider, clock} = start_fixture(cpu: 1000)

    stages = [
      %{commands: [command("a", priority: 1), command("b")]},
      %{commands: [command("a"), command("b")]},
      %{commands: [command("a")]}
    ]

    task = launch(stages, provider, clock)
    assert_receive {:started, "a", first}, 30_000
    send(first, {:finish, 3})
    assert_receive {:started, id, second}, 30_000
    assert id == "b"
    send(second, {:finish, 0})
    assert_receive {:started, next_id, third}, 30_000
    assert next_id == "b"
    send(third, {:finish, 0})

    assert {:error, _, [[%{id: "a", exit_code: 3}, %{id: "b"}], [%{id: "b"}], []]} =
             Task.await(task, 30_000)
  end

  test "infeasible static heads settle before independent chains are admitted" do
    for fail_fast? <- [false, true] do
      {_fixture, provider, clock} = start_fixture(cpu: 1000)

      stages = [
        %{commands: [command("a", memory_mib: 512, priority: 1), command("b")]},
        %{commands: [command("a"), command("b")]}
      ]

      task = launch(stages, provider, clock, budget: [memory_mib: 256], fail_fast?: fail_fast?)

      if fail_fast? do
        assert {:error, _, [[%{id: "a", admission_reason: :explicit_memory_ceiling}], []]} =
                 Task.await(task, 30_000)
      else
        assert_receive {:started, "b", first}, 30_000
        send(first, {:finish, 0})
        assert_receive {:started, "b", second}, 30_000
        send(second, {:finish, 0})

        assert {:error, _, [[failure, %{id: "b"}], [%{id: "b"}]]} =
                 Task.await(task, 30_000)

        assert %{id: "a", admission_reason: :explicit_memory_ceiling} = failure
      end

      refute_received {:started, "a", _pid}
    end
  end

  test "static owner death cancels active work without exposing its successor" do
    {_fixture, provider, clock} = start_fixture(cpu: 1000)
    stages = [%{commands: [command("a")]}, %{commands: [command("a")]}]
    task = launch(stages, provider, clock)

    assert_receive {:blitz_event, :run_started, %{scheduler: scheduler}}, 30_000
    assert_receive {:started, "a", worker}, 30_000
    scheduler_ref = Process.monitor(scheduler)
    worker_ref = Process.monitor(worker)
    assert Task.shutdown(task, :brutal_kill) == nil
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _reason}, 30_000
    assert_receive {:DOWN, ^scheduler_ref, :process, ^scheduler, :normal}, 30_000
    refute_received {:started, "a", _pid}
  end

  test "a current discovery sample may admit initial work but does not survive active drain" do
    {_fixture, provider, clock} = start_fixture(cpu: 1000, headroom: :required)
    detect = provider.detect

    provider = %{
      provider
      | detect: fn ceilings ->
          Map.put(detect.(ceilings), :initial_sample, %{
            status: :ok,
            headroom_mib: 1024,
            scope: :fixture,
            observed_at: clock.(),
            id: :discovery
          })
        end
    }

    task =
      launch([%{commands: [command("a"), command("b")]}], provider, clock, memory_wait_timeout: 0)

    assert_receive {:started, "a", first}, 30_000
    send(first, {:finish, 0})

    assert {:error, _,
            [[%{id: "a", exit_code: 0}, %{id: "b", admission_reason: :memory_telemetry_timeout}]]} =
             Task.await(task, 30_000)

    refute_received {:started, "b", _}
  end

  test "stale discovery headroom cannot authorize initial admission" do
    {_fixture, provider, clock} = start_fixture(cpu: 1000, headroom: :required)
    detect = provider.detect

    provider = %{
      provider
      | detect: fn ceilings ->
          Map.put(detect.(ceilings), :initial_sample, %{
            status: :ok,
            headroom_mib: 1024,
            scope: :fixture,
            observed_at: clock.() - 101,
            id: :discovery
          })
        end
    }

    task = launch([%{commands: [command("a")]}], provider, clock, memory_wait_timeout: 0)

    assert {:error, _, [[%{id: "a", admission_reason: :memory_telemetry_timeout}]]} =
             Task.await(task, 30_000)

    refute_received {:started, "a", _}
  end

  test "initial empty-active shortage recovers through a fake monotonic tick" do
    {fixture, provider, clock} = start_fixture(headroom: 64)
    task = launch([%{commands: [command("recover")]}], provider, clock)
    assert_receive {:blitz_event, :run_started, %{scheduler: scheduler}}, 30_000
    assert_receive {:blitz_event, :admission_blocked, %{reason: :memory}}, 30_000
    assert_receive {:blitz_event, :memory_wait_started, _}, 30_000
    tick(fixture, scheduler, 250, 1024)
    assert_receive {:started, "recover", child}, 30_000
    send(child, {:finish, 0})
    assert {:ok, [[result]]} = Task.await(task, 30_000)
    assert result.queue_wait_ms == 250
    assert result.duration_ms == 5
    assert_receive {:blitz_event, :run_finished, %{memory_wait_ms: 250}}, 30_000
  end

  test "zero shared wait distinguishes telemetry from headroom and fail-fast from collect-all" do
    for {headroom, reason} <- [
          {64, :memory_headroom_timeout},
          {:required, :memory_telemetry_timeout}
        ],
        fail_fast? <- [false, true] do
      {_fixture, provider, clock} = start_fixture(headroom: headroom)

      task =
        launch([%{commands: [command("a"), command("b")]}], provider, clock,
          memory_wait_timeout: 0,
          fail_fast?: fail_fast?
        )

      assert {:error, error, [results]} = Task.await(task, 30_000)
      assert length(results) == if(fail_fast?, do: 1, else: 2)

      assert Enum.all?(
               results,
               &(&1.admission_reason == reason and &1.failure_kind == :startup_error)
             )

      assert error.failures == results
    end
  end

  test "memory wait allowance remains spent after a recovered job and is shared by later chains" do
    {fixture, provider, clock} = start_fixture(cpu: 1000, headroom: 64)

    task =
      launch([%{commands: Enum.map(["a", "b", "c"], &command/1)}], provider, clock,
        memory_wait_timeout: 1000
      )

    assert_receive {:blitz_event, :run_started, %{scheduler: scheduler}}, 30_000
    assert_receive {:blitz_event, :admission_blocked, %{item: 0, reason: :memory}}, 30_000
    assert_receive {:blitz_event, :memory_wait_started, _}, 30_000
    tick(fixture, scheduler, 500, 200)
    assert_receive {:started, "a", child}, 30_000
    Agent.update(fixture, &%{&1 | headroom: 64})
    send(child, {:finish, 0})
    assert_receive {:blitz_event, :admission_blocked, %{item: 1, reason: :memory}}, 30_000
    assert_receive {:blitz_event, :memory_wait_started, _}, 30_000
    tick(fixture, scheduler, 1000, 64)
    assert {:error, _error, [[success, b, c]]} = Task.await(task, 30_000)
    assert success.exit_code == 0
    assert b.admission_reason == :memory_headroom_timeout
    assert c.admission_reason == :memory_headroom_timeout
    assert_receive {:blitz_event, :run_finished, %{memory_wait_ms: 1000}}, 30_000
  end

  test "known-then-unknown telemetry holds until recovery instead of using stale headroom" do
    {fixture, provider, clock} = start_fixture(cpu: 1000)
    task = launch([%{commands: [command("a"), command("b")]}], provider, clock)
    assert_receive {:blitz_event, :run_started, %{scheduler: scheduler}}, 30_000
    assert_receive {:started, "a", child}, 30_000
    Agent.update(fixture, &%{&1 | headroom: :unsupported})
    send(child, {:finish, 0})
    assert_receive {:blitz_event, :degraded, _}, 30_000
    assert_receive {:blitz_event, :admission_blocked, %{item: 1, reason: :telemetry}}, 30_000
    assert_receive {:blitz_event, :memory_wait_started, _}, 30_000
    tick(fixture, scheduler, 250, 3000)
    assert_receive {:blitz_event, :recovered, _}, 30_000
    assert_receive {:started, "b", child}, 30_000
    send(child, {:finish, 0})
    assert {:ok, [[_, _]]} = Task.await(task, 30_000)
  end

  test "elasticity integrates two intervals, one grant and no reuse of launch credit" do
    {fixture, provider, clock} = start_fixture(cpu: 2000)

    task =
      launch([%{commands: Enum.map(["a", "b", "c", "d"], &command/1)}], provider, clock,
        elastic_cpu?: true
      )

    assert_receive {:blitz_event, :run_started, %{scheduler: scheduler}}, 30_000
    assert_receive {:started, "a", a}, 30_000
    assert_receive {:started, "b", b}, 30_000
    assert_receive {:blitz_event, :admitted, %{id: "b"}}, 30_000
    tick(fixture, scheduler, 1000, 3000)
    assert_receive {:blitz_event, :elastic_confirmation, %{confirmations: 0}}, 30_000
    tick(fixture, scheduler, 2000, 3000)
    assert_receive {:blitz_event, :elastic_confirmation, %{confirmations: 1}}, 30_000
    tick(fixture, scheduler, 3000, 3000)
    assert_receive {:blitz_event, :elastic_confirmation, %{confirmations: 2}}, 30_000
    assert_receive {:started, "c", c}, 30_000
    send(c, {:finish, 0})
    send(a, {:finish, 0})
    assert_receive {:started, "d", d}, 30_000
    send(b, {:finish, 0})
    send(d, {:finish, 0})
    assert {:ok, [[_, _, _, _]]} = Task.await(task, 30_000)
    assert_receive {:blitz_event, :run_finished, %{elastic: 1, max_weight: 3000}}, 30_000
  end

  test "nominal mode and explicit CPU ceilings never probe pressure" do
    for options <- [[], [elastic_cpu?: true, budget: [cpu: 2]]] do
      {fixture, provider, clock} = start_fixture()

      task =
        launch(
          [%{commands: [command("a"), command("b"), command("c")]}],
          provider,
          clock,
          options
        )

      assert_receive {:started, "a", a}, 30_000
      assert_receive {:started, "b", b}, 30_000
      send(a, {:finish, 0})
      assert_receive {:started, "c", c}, 30_000
      send(b, {:finish, 0})
      send(c, {:finish, 0})
      assert {:ok, _} = Task.await(task, 30_000)
      assert Agent.get(fixture, & &1.pressure_probes) == 0
    end
  end

  test "killed worker recovers its latest bounded tail and blocks its own successor" do
    {_fixture, provider, clock} = start_fixture()
    owner = self()

    executor = fn command, options ->
      OutputBuffer.new(command.id,
        emit_output?: false,
        tail_store: options.tail_store,
        tail_store_key: options.tail_store_key
      )
      |> OutputBuffer.emit("retained\n")

      send(owner, {:stored, self()})

      receive do
        :continue -> Result.from_command(command, 0, 0, [])
      end
    end

    task =
      Task.async(fn ->
        Runner.run(
          [%{commands: [command("a")]}, %{commands: [command("a")]}],
          [announce?: false],
          provider: provider,
          clock: clock,
          executor: executor,
          event_sink: owner
        )
      end)

    assert_receive {:stored, worker}, 30_000
    Process.exit(worker, :kill)
    assert {:error, _, [[failure], []]} = Task.await(task, 30_000)
    assert failure.failure_kind == :worker_crash
    assert failure.output_tail == ["retained"]

    assert_receive {:blitz_event, :output_metrics,
                    %{
                      item: 0,
                      complete?: false,
                      output_chunks: 1,
                      output_bytes: 9,
                      output_lines: 1
                    }},
                   30_000

    refute_received {:blitz_event, :output_metrics, _}
  end

  test "output metrics are aggregated once per actual attempt and include final partial lines" do
    {_fixture, provider, clock} = start_fixture()
    owner = self()

    assert {:ok, [[_]]} =
             Runner.run(
               [%{commands: [command("output")]}],
               [announce?: false, emit_output?: false],
               provider: provider,
               clock: clock,
               event_sink: owner,
               executor: fn command, options ->
                 buffer =
                   OutputBuffer.new(command.id,
                     emit_output?: false,
                     tail_store: options.tail_store,
                     tail_store_key: options.tail_store_key
                   )
                   |> OutputBuffer.emit("first\nsecond")
                   |> OutputBuffer.flush()

                 Result.from_command(command, 0, 0, OutputBuffer.tail(buffer))
               end
             )

    assert_receive {:blitz_event, :output_metrics,
                    %{
                      item: 0,
                      complete?: true,
                      output_chunks: 1,
                      output_bytes: 12,
                      output_lines: 2,
                      output_emit_us: emit_us,
                      output_io_us: 0
                    }},
                   30_000

    assert is_integer(emit_us) and emit_us >= 0

    assert_receive {:blitz_event, :run_finished,
                    %{
                      output_chunks: 1,
                      output_bytes: 12,
                      output_lines: 2,
                      output_emit_us: ^emit_us,
                      output_io_us: 0
                    }},
                   30_000

    refute_received {:blitz_event, :output_metrics, _}
  end

  test "public options reject private hooks and bad values before any work or empty-plan probe" do
    for opts <- [
          [memory_wait_timeout: -1],
          [diagnostics: :verbose],
          [elastic_cpu?: 1],
          [provider: :fake],
          [clock: fn -> 0 end],
          [budget: [cpu: 0]],
          [timeout: 0]
        ] do
      assert_raise ArgumentError, fn -> Runner.run([], opts) end
    end

    assert Runner.validate_options!([])[:elastic_cpu?] == false
    provider = %{detect: fn _ -> raise "empty run must not detect" end}

    assert {:ok, [[], []]} =
             Runner.run([%{commands: []}, %{commands: []}], [timeout: 1], provider: provider)
  end

  test "diagnostics are independent of child output and announcements" do
    {_fixture, provider, clock} = start_fixture()

    output =
      capture_io(fn ->
        assert {:ok, [[_]]} =
                 Runner.run(
                   [%{commands: [command("a")]}],
                   [announce?: false, emit_output?: false, diagnostics: :summary],
                   provider: provider,
                   clock: clock,
                   executor: fn command, _opts -> Result.from_command(command, 0, 0, []) end
                 )
      end)

    assert output =~ "Blitz run_started:"
    assert output =~ "Blitz run_finished:"
    refute output =~ "Blitz admitted:"
    refute output =~ "==>"
  end

  test "Darwin cached sample debit survives a completion until a genuinely fresh probe" do
    {fixture, provider, clock} =
      start_fixture(platform: {:unix, :darwin}, cpu: 2000, headroom: 500)

    commands = Enum.map(["a", "b", "c"], &command(&1, memory_mib: 200))
    task = launch([%{commands: commands}], provider, clock)
    assert_receive {:blitz_event, :run_started, %{scheduler: scheduler}}, 30_000
    assert_receive {:started, "a", a}, 30_000
    assert_receive {:started, "b", b}, 30_000
    assert Agent.get(fixture, & &1.probes) == 1
    send(b, {:finish, 0})

    assert_receive {:blitz_event, :admission_blocked,
                    %{item: 2, reason: :memory, sample_debit: 400, reserved: 200}},
                   30_000

    assert Agent.get(fixture, & &1.probes) == 1
    tick(fixture, scheduler, 250, 500)
    assert_receive {:started, "c", c}, 30_000
    send(c, {:finish, 0})
    send(a, {:finish, 0})
    assert {:ok, [[_, _, _]]} = Task.await(task, 30_000)
    assert Agent.get(fixture, & &1.probes) == 2
  end

  test "blocked Darwin telemetry never stalls active completions or charges inspection as empty wait" do
    {fixture, provider, clock} = start_fixture(platform: {:unix, :darwin})
    task = launch([%{commands: [command("a"), command("b"), command("c")]}], provider, clock)
    assert_receive {:started, "a", a}, 30_000
    assert_receive {:started, "b", b}, 30_000
    Agent.update(fixture, &%{&1 | now: 1000, block_probe?: true})
    send(b, {:finish, 0})
    assert_receive {:resource_probe, probe}, 30_000
    send(a, {:finish, 0})
    assert_receive {:blitz_event, :completed, %{item: 0}}, 30_000
    Agent.update(fixture, &%{&1 | now: 3000, block_probe?: false})
    send(probe, :release_probe)
    assert_receive {:started, "c", c}, 30_000
    send(c, {:finish, 0})
    assert {:ok, [[_, _, _]]} = Task.await(task, 30_000)
    assert_receive {:blitz_event, :run_finished, %{memory_wait_ms: 0}}, 30_000
    assert Agent.get(fixture, & &1.probes) == 2
  end
end
