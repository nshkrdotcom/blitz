defmodule Blitz.RunnerAdapterTest do
  use ExUnit.Case, async: true

  alias Blitz.{Command, Result, Runner}

  defmodule Adapter do
    def conflict(item, context),
      do: Map.get(context[:scopes] || %{}, item.index, %{reads: [], writes: []})

    def prepared_conflict(item, _metadata, context),
      do: Map.get(context[:prepared_scopes] || %{}, item.index, conflict(item, context))

    def prepare(item, context) do
      send(context.owner, {:prepare, item.index, self(), context.inspection_available?})
      if context[:prepare_hook], do: context.prepare_hook.(item)

      if context[:block_prepare] == item.index do
        receive do
          :continue -> :ok
        end
      end

      if context[:raise_prepare] == item.index, do: raise("cannot revoke pending state")

      if item.index in (context[:skips] || []),
        do: {:skip, %{index: item.index}},
        else:
          {:run, item.command, %{index: item.index, inspected?: context.inspection_available?}}
    end

    def finish(item, result, metadata, context) do
      send(context.owner, {:verify, item.index, self(), context.inspection_available?})

      if context[:block_finish] == item.index do
        receive do
          :continue -> :ok
        end
      end

      {:ok, result, Map.put(metadata, :finalized?, true)}
    end
  end

  defmodule SplitAdapter do
    alias Blitz.RunnerAdapterTest.Adapter

    defdelegate conflict(item, context), to: Adapter
    defdelegate prepared_conflict(item, metadata, context), to: Adapter
    defdelegate prepare(item, context), to: Adapter
    defdelegate finish(item, result, metadata, context), to: Adapter

    def before_command(_metadata, _context), do: :ok
  end

  defp command(id, label, resources \\ []) do
    Command.new(id: id, command: "fixture", args: [label], resources: resources)
  end

  defp fixture(cpu \\ 3000, memory \\ 4096) do
    %{
      cpu_millicpus: cpu,
      detected_cpu_millicpus: cpu,
      explicit_cpu_millicpus: nil,
      explicit_memory_mib: nil,
      physical_memory_mib: 8192,
      usable_physical_memory_mib: 6963,
      initial_sample: %{
        status: :ok,
        headroom_mib: memory,
        scope: :fixture,
        observed_at: System.monotonic_time(:millisecond),
        id: make_ref()
      },
      platform: {:unix, :linux}
    }
  end

  defp provider(budget) do
    %{
      detect: fn _opts -> budget end,
      sample: fn _budget, _opts ->
        %{
          budget.initial_sample
          | observed_at: System.monotonic_time(:millisecond),
            id: make_ref()
        }
      end,
      elastic_sample: fn _budget -> raise "unnecessary pressure probe" end
    }
  end

  defp executor(owner) do
    fn command, _options ->
      send(owner, {:execute, hd(command.args), self()})

      receive do
        {:finish, code} -> Result.from_command(command, code, 3, [hd(command.args)])
      end
    end
  end

  defp cleanup_guard(owner) do
    worker = self()
    context = Process.get({Blitz.ProcessExecution, :cleanup_context})

    spawn(fn ->
      worker_ref = Process.monitor(worker)
      observer_ref = Process.monitor(owner)
      :ets.insert(context.registry, {self(), self(), :guard})
      token = make_ref()
      send(context.coordinator, {:blitz_guard_register, self(), worker, token})

      receive do
        {:blitz_guard_registered, ^token, :ok} -> :ok
      end

      send(owner, {:guard_ready, worker, self()})

      receive do
        {:DOWN, ^worker_ref, :process, ^worker, _reason} ->
          send(owner, {:cleanup_waiting, self()})

          receive do
            :allow_cleanup -> :ok
            {:DOWN, ^observer_ref, :process, ^owner, _reason} -> :ok
          end

        {:DOWN, ^observer_ref, :process, ^owner, _reason} ->
          :ok
      end
    end)
  end

  defp run(stages, context, budget \\ fixture(), options \\ []) do
    owner = self()
    context = Map.put(context, :owner, owner)

    Task.async(fn ->
      Runner.run_with_adapter(
        stages,
        Keyword.merge([announce?: false, emit_output?: false], options),
        Map.get(context, :adapter, Adapter),
        context,
        provider: provider(budget),
        executor: executor(owner),
        event_sink: owner
      )
    end)
  end

  test "validated skips are separate from real results and unblock the next same-ID item" do
    stages = [
      %{commands: [command("a", "cached", memory_mib: 99_999)]},
      %{commands: [command("a", "next")]}
    ]

    task = run(stages, %{skips: [0]})
    assert_receive {:prepare, 0, _, true}, 30_000
    assert_receive {:prepare, 1, _, true}, 30_000
    assert_receive {:execute, "next", child}, 30_000
    send(child, {:finish, 0})
    assert {:ok, [[], [result]], outcomes} = Task.await(task, 30_000)
    assert result.output_tail == ["next"]
    assert outcomes[0].status == :skipped
    assert outcomes[0].result == nil
    assert outcomes[1].metadata.finalized?
    refute_received {:execute, "cached", _}
  end

  test "observed failure cancels a blocked preparation and finalizes before returning" do
    task =
      run([%{commands: [command("a", "a"), command("b", "b")]}], %{block_prepare: 1}, fixture(),
        fail_fast?: true
      )

    assert_receive {:execute, "a", child}, 30_000
    assert_receive {:prepare, 1, preparation, true}, 30_000
    monitor = Process.monitor(preparation)
    send(child, {:finish, 7})
    assert_receive {:DOWN, ^monitor, :process, ^preparation, :killed}, 30_000
    assert_receive {:verify, 0, _, true}, 30_000
    assert {:error, error, [[result]], outcomes} = Task.await(task, 30_000)
    assert result.exit_code == 7
    assert error.failures == [result]
    assert outcomes[0].metadata.finalized?
    assert outcomes[1].status == :blocked
    refute_received {:execute, "b", _}
  end

  test "blocked verification retains the successor fence while independent completion stays responsive" do
    stages = [
      %{commands: [command("a", "a1"), command("b", "b1")]},
      %{commands: [command("a", "a2")]}
    ]

    task = run(stages, %{block_finish: 0})
    assert_receive {:execute, "a1", first}, 30_000
    assert_receive {:execute, "b1", independent}, 30_000
    send(first, {:finish, 0})
    assert_receive {:verify, 0, verifier, true}, 30_000
    send(independent, {:finish, 0})
    assert_receive {:blitz_event, :completed, %{item: 1}}, 30_000
    # Completion is observable before releasing the verifier. No timing sleep
    # is used to infer overlap or to claim a successor has started.
    send(verifier, :continue)
    assert_receive {:verify, 1, _, true}, 30_000
    assert_receive {:execute, "a2", successor}, 30_000
    send(successor, {:finish, 0})
    assert {:ok, [[_, _], [_]], outcomes} = Task.await(task, 30_000)
    assert Enum.all?(outcomes, fn {_index, outcome} -> outcome.metadata.finalized? end)
  end

  test "conflicts follow input order while disjoint writers may overlap" do
    commands = [
      command("writer", "writer"),
      command("other", "other"),
      command("reader", "reader", priority: 20)
    ]

    scopes = %{
      0 => %{reads: [], writes: [:shared]},
      1 => %{reads: [], writes: [:independent]},
      2 => %{reads: [:shared], writes: []}
    }

    task = run([%{commands: commands}], %{scopes: scopes})
    assert_receive {:execute, "writer", writer}, 30_000
    assert_receive {:execute, "other", other}, 30_000
    send(writer, {:finish, 0})
    assert_receive {:verify, 0, _, true}, 30_000
    assert_receive {:execute, "reader", reader}, 30_000
    send(reader, {:finish, 0})
    send(other, {:finish, 0})
    assert {:ok, [[_, _, _]], _} = Task.await(task, 30_000)
  end

  test "tight empty-active capacity uses lightweight fallback without inspection or deadlock" do
    task =
      run([%{commands: [command("small", "small", memory_mib: 64)]}], %{}, fixture(1000, 128))

    assert_receive {:prepare, 0, _, false}, 30_000
    assert_receive {:execute, "small", child}, 30_000
    send(child, {:finish, 0})
    assert_receive {:verify, 0, _, false}, 30_000
    assert {:ok, [[_]], outcomes} = Task.await(task, 30_000)
    refute outcomes[0].metadata.inspected?
  end

  test "preparation failure cannot launch an unrevoked command" do
    task = run([%{commands: [command("a", "a")]}], %{raise_prepare: 0})
    assert {:error, error, [[failure]], _} = Task.await(task, 30_000)
    assert failure.failure_kind == :startup_error
    assert failure.failure_reason =~ "cannot revoke pending state"
    assert error.failures == [failure]
    refute_received {:execute, _, _}
  end

  test "owner cancellation synchronously terminates the one preparation worker" do
    test_owner = self()

    {owner, owner_ref} =
      spawn_monitor(fn ->
        Runner.run_with_adapter(
          [%{commands: [command("a", "a")]}],
          [announce?: false, emit_output?: false],
          Adapter,
          %{owner: test_owner, block_prepare: 0},
          provider: provider(fixture()),
          executor: executor(test_owner),
          event_sink: test_owner
        )
      end)

    assert_receive {:blitz_event, :run_started, %{scheduler: scheduler}}, 30_000
    scheduler_ref = Process.monitor(scheduler)
    assert_receive {:prepare, 0, worker, true}, 30_000
    worker_ref = Process.monitor(worker)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, 30_000
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}, 30_000
    assert_receive {:DOWN, ^scheduler_ref, :process, ^scheduler, _}, 30_000
  end

  test "new dependency scope defers a provisional skip until the earlier writer is finalized" do
    scopes = %{0 => %{reads: [], writes: [:changed]}, 1 => %{reads: [:old], writes: []}}
    prepared = %{1 => %{reads: [:changed], writes: []}}

    task =
      run(
        [%{commands: [command("writer", "writer"), command("reader", "cached")]}],
        %{scopes: scopes, prepared_scopes: prepared, skips: [1]}
      )

    assert_receive {:execute, "writer", writer}, 30_000
    assert_receive {:prepare, 1, _, true}, 30_000
    assert_receive {:blitz_event, :admission_blocked, %{item: 1, reason: :conflict}}, 30_000
    send(writer, {:finish, 0})
    assert_receive {:verify, 0, _, true}, 30_000
    assert_receive {:prepare, 1, _, true}, 30_000
    assert {:ok, [[result]], outcomes} = Task.await(task, 30_000)
    assert result.id == "writer"
    assert outcomes[1].status == :skipped
    refute_received {:execute, "cached", _}
  end

  test "a no-op conditional writer drops its fence while independent readers remain active" do
    scopes = %{
      0 => %{reads: [:a], writes: []},
      1 => %{reads: [:b], writes: :all},
      2 => %{reads: [:b], writes: []}
    }

    prepared = %{1 => %{reads: [:b], writes: []}}

    stages = [
      %{commands: [command("a", "active"), command("b", "conditional")]},
      %{commands: [command("b", "next")]}
    ]

    task = run(stages, %{scopes: scopes, prepared_scopes: prepared, skips: [1]})
    assert_receive {:execute, "active", active}, 30_000
    assert_receive {:prepare, 1, _, true}, 30_000
    assert_receive {:execute, "next", next}, 30_000
    send(next, {:finish, 0})
    send(active, {:finish, 0})
    assert {:ok, [[_], [_]], outcomes} = Task.await(task, 30_000)
    assert outcomes[1].status == :skipped
  end

  test "speculative scope discovery overlaps peer preparation without authorizing a skip" do
    stages = [
      %{commands: [command("a", "first-a"), command("b", "first-b")]},
      %{commands: [command("a", "preflight-a"), command("b", "preflight-b")]},
      %{commands: [command("a", "next-a"), command("b", "next-b")]}
    ]

    reader_a = %{reads: [:a], writes: []}
    reader_b = %{reads: [:b], writes: []}
    unresolved = %{reads: :all, writes: :all}

    scopes = %{
      0 => reader_a,
      1 => reader_b,
      2 => unresolved,
      3 => unresolved,
      4 => reader_a,
      5 => reader_b
    }

    task =
      run(stages, %{
        adapter: SplitAdapter,
        scopes: scopes,
        prepared_scopes: %{2 => reader_a, 3 => reader_b},
        skips: [2, 3],
        block_prepare: 2
      })

    assert_receive {:execute, "first-a", first_a}, 30_000
    assert_receive {:execute, "first-b", first_b}, 30_000
    send(first_a, {:finish, 0})
    assert_receive {:prepare, 2, peer, true}, 30_000

    # The peer cannot finish preparation until this test releases it. The
    # second preflight must nevertheless discover its scope during that gate.
    assert_receive {:prepare, 3, _, true}, 30_000
    send(peer, :continue)
    assert_receive {:execute, "next-a", next_a}, 30_000
    refute_received {:execute, "next-b", _}

    # The speculative skip is not evidence. Preparation runs again only once
    # the actual same-ID predecessor has successfully finalized.
    send(first_b, {:finish, 0})
    assert_receive {:verify, 1, _, true}, 30_000
    assert_receive {:prepare, 3, _, true}, 30_000
    assert_receive {:execute, "next-b", next_b}, 30_000
    send(next_a, {:finish, 0})
    send(next_b, {:finish, 0})

    assert {:ok, [[_, _], [], [_, _]], outcomes} = Task.await(task, 30_000)
    assert outcomes[2].status == :skipped
    assert outcomes[3].status == :skipped
  end

  test "coordinator crash cannot return before its evidence worker has stopped" do
    test_owner = self()

    {owner, owner_ref} =
      spawn_monitor(fn ->
        try do
          Runner.run_with_adapter(
            [%{commands: [command("a", "a")]}],
            [announce?: false, emit_output?: false],
            Adapter,
            %{owner: test_owner, block_prepare: 0},
            provider: provider(fixture()),
            executor: executor(test_owner),
            event_sink: test_owner
          )
        catch
          :exit, _reason -> send(test_owner, :runner_unwound)
        end
      end)

    assert_receive {:blitz_event, :run_started, %{scheduler: scheduler}}, 30_000
    assert_receive {:prepare, 0, worker, true}, 30_000
    Process.exit(scheduler, :kill)
    assert_receive :runner_unwound, 30_000
    refute Process.alive?(worker)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, :normal}, 30_000
  end

  test "opaque callback preparation starts only after an earlier reader is durably finalized" do
    scopes = %{
      0 => %{reads: [:input], writes: []},
      1 => %{reads: [], writes: :all, prepare_read_only?: false}
    }

    task =
      run(
        [%{commands: [command("reader", "reader"), command("opaque", "opaque")]}],
        %{scopes: scopes, block_finish: 0}
      )

    assert_receive {:execute, "reader", reader}, 30_000
    send(reader, {:finish, 0})
    assert_receive {:verify, 0, verifier, true}, 30_000
    # This gate is the durable-finalization boundary, not an arbitrary delay.
    refute_received {:prepare, 1, _, _}
    send(verifier, :continue)
    assert_receive {:prepare, 1, _, true}, 30_000
    assert_receive {:execute, "opaque", opaque}, 30_000
    send(opaque, {:finish, 0})
    assert {:ok, [[_, _]], _} = Task.await(task, 30_000)
  end

  test "a crashed writer keeps its reservation and conflict until guardian cleanup acknowledges" do
    owner = self()

    commands = [
      command("writer", "writer"),
      command("reader", "reader"),
      command("independent", "independent")
    ]

    scopes = %{
      0 => %{reads: [], writes: [:shared]},
      1 => %{reads: [:shared], writes: []},
      2 => %{reads: [:independent], writes: []}
    }

    task =
      Task.async(fn ->
        Runner.run_with_adapter(
          [%{commands: commands}],
          [announce?: false, emit_output?: false],
          Adapter,
          %{owner: owner, scopes: scopes},
          provider: provider(fixture()),
          event_sink: owner,
          executor: fn command, options ->
            if command.id == "writer", do: cleanup_guard(owner)
            executor(owner).(command, options)
          end
        )
      end)

    assert_receive {:execute, "writer", writer}, 30_000
    assert_receive {:guard_ready, ^writer, guard}, 30_000
    assert_receive {:execute, "independent", independent}, 30_000
    Process.exit(writer, :kill)
    assert_receive {:cleanup_waiting, ^guard}, 30_000
    send(independent, {:finish, 0})
    assert_receive {:blitz_event, :completed, %{item: 2}}, 30_000
    # A separate completed worker proves the coordinator is responsive during
    # cleanup; the writer's fence is still closed at this synchronized boundary.
    refute_received {:blitz_event, :completed, %{item: 0}}
    refute_received {:prepare, 1, _, _}
    send(guard, :allow_cleanup)
    assert_receive {:verify, 0, _, true}, 30_000
    assert_receive {:execute, "reader", reader}, 30_000
    send(reader, {:finish, 0})
    assert {:error, _, [[failure, _, _]], outcomes} = Task.await(task, 30_000)
    assert failure.failure_kind == :worker_crash
    assert outcomes[0].metadata.finalized?
    refute Process.alive?(guard)
  end

  test "global read scopes overlap readers while fencing subsequent writers" do
    commands = [command("wide", "wide"), command("reader", "reader"), command("writer", "writer")]

    scopes = %{
      0 => %{reads: :all, writes: []},
      1 => %{reads: [:shared], writes: MapSet.new()},
      2 => %{reads: [:shared], writes: [:shared]}
    }

    task = run([%{commands: commands}], %{scopes: scopes})
    assert_receive {:execute, "wide", wide}, 30_000
    assert_receive {:execute, "reader", reader}, 30_000
    refute_received {:execute, "writer", _}
    send(wide, {:finish, 0})
    assert_receive {:verify, 0, _, true}, 30_000
    refute_received {:execute, "writer", _}
    send(reader, {:finish, 0})
    assert_receive {:execute, "writer", writer}, 30_000
    send(writer, {:finish, 0})
    assert {:ok, [[_, _, _]], _} = Task.await(task, 30_000)
  end

  test "fail-fast stops pending launches immediately while crashed-worker cleanup is still blocked" do
    owner = self()

    commands = [
      command("failed", "failed", cpu: 2),
      command("active", "active"),
      command("pending", "pending")
    ]

    task =
      Task.async(fn ->
        Runner.run_with_adapter(
          [%{commands: commands}],
          [announce?: false, emit_output?: false, fail_fast?: true],
          Adapter,
          %{owner: owner},
          provider: provider(fixture()),
          event_sink: owner,
          executor: fn command, options ->
            if command.id == "failed", do: cleanup_guard(owner)
            executor(owner).(command, options)
          end
        )
      end)

    assert_receive {:execute, "failed", failed}, 30_000
    assert_receive {:guard_ready, ^failed, guard}, 30_000
    assert_receive {:execute, "active", active}, 30_000
    Process.exit(failed, :kill)
    assert_receive {:cleanup_waiting, ^guard}, 30_000
    send(active, {:finish, 0})
    assert_receive {:verify, 1, _, true}, 30_000
    refute_received {:prepare, 2, _, _}
    refute_received {:execute, "pending", _}
    send(guard, :allow_cleanup)
    assert {:error, _, [[failure, success]], outcomes} = Task.await(task, 30_000)
    assert failure.failure_kind == :worker_crash
    assert success.exit_code == 0
    assert outcomes[2].status == :blocked
  end

  test "a failed preparation awaiting cleanup retains its startup error under fail-fast pruning" do
    owner = self()

    task =
      run(
        [%{commands: [command("failed", "failed"), command("pending", "pending")]}],
        %{block_prepare: 0, prepare_hook: fn _item -> cleanup_guard(owner) end},
        fixture(),
        fail_fast?: true
      )

    assert_receive {:prepare, 0, preparation, true}, 30_000
    assert_receive {:guard_ready, ^preparation, guard}, 30_000
    Process.exit(preparation, :kill)
    assert_receive {:cleanup_waiting, ^guard}, 30_000
    send(guard, :allow_cleanup)
    assert {:error, error, [[failure]], outcomes} = Task.await(task, 30_000)
    assert failure.failure_kind == :startup_error
    assert failure.failure_reason =~ "preparation failed"
    assert error.failures == [failure]
    assert outcomes[0].status == :executed
    assert outcomes[1].status == :blocked
    refute_received {:execute, _, _}
  end
end
