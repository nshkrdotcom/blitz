defmodule Blitz.SchedulerTest do
  use ExUnit.Case, async: true

  alias Blitz.{Cleanup, ProcessExecution, Scheduler}
  alias Blitz.TestSupport.RunnerFixture

  @quiet [announce?: false, emit_output?: false, budget: [cpu: 1, memory_mib: 384]]

  defp job(owner, label) do
    %{
      id: label,
      resources: %{cpu: 1, memory_mib: 384},
      work: fn ->
        send(owner, {:entered, label, self()})

        receive do
          :release -> label
        after
          30_000 -> exit(:gate_timeout)
        end
      end
    }
  end

  test "dynamic jobs share admission and queued cancellation completes once" do
    scheduler = Scheduler.start(self(), @quiet, provider: RunnerFixture.provider())
    pid = scheduler.pid
    a = make_ref()
    b = make_ref()
    c = make_ref()

    try do
      assert :ok = Scheduler.submit(scheduler, a, job(self(), "a"))
      assert_receive {:entered, "a", worker}, 30_000
      assert :ok = Scheduler.submit(scheduler, b, job(self(), "b"))
      assert :ok = Scheduler.submit(scheduler, c, job(self(), "c"))
      assert :ok = Scheduler.cancel(scheduler, b)
      assert_receive {:completed, ^pid, ^b, :canceled}, 30_000
      Scheduler.acknowledge(scheduler, b)
      refute_received {:entered, "b", _}
      refute_received {:entered, "c", _}
      send(worker, :release)
      assert_receive {:completed, ^pid, ^a, {:ok, "a"}}, 30_000
      Scheduler.acknowledge(scheduler, a)
      assert_receive {:entered, "c", next}, 30_000
      send(next, :release)
      assert_receive {:completed, ^pid, ^c, {:ok, "c"}}, 30_000
      Scheduler.acknowledge(scheduler, c)
      refute_received {:completed, ^pid, ^b, _}
    after
      Scheduler.close(scheduler)
    end
  end

  test "active cancellation settles before the next job can use its reservation" do
    scheduler = Scheduler.start(self(), @quiet, provider: RunnerFixture.provider())
    pid = scheduler.pid
    a = make_ref()
    b = make_ref()

    try do
      :ok = Scheduler.submit(scheduler, a, job(self(), "active"))
      assert_receive {:entered, "active", worker}, 30_000
      :ok = Scheduler.submit(scheduler, b, job(self(), "next"))
      :ok = Scheduler.cancel(scheduler, a)
      assert_receive {:completed, ^pid, ^a, :canceled}, 30_000
      refute Process.alive?(worker)
      Scheduler.acknowledge(scheduler, a)
      assert_receive {:entered, "next", next}, 30_000
      send(next, :release)
      assert_receive {:completed, ^pid, ^b, {:ok, "next"}}, 30_000
      Scheduler.acknowledge(scheduler, b)
    after
      Scheduler.close(scheduler)
    end
  end

  test "fail-fast cancels queued and local work but settles active commands normally" do
    owner = self()

    executor = fn command, _options ->
      send(owner, {:entered, "command", self()})

      receive do
        :release -> Blitz.Result.from_command(command, 0, 1, [])
      after
        30_000 -> exit(:gate_timeout)
      end
    end

    opts = Keyword.put(@quiet, :budget, cpu: 2, memory_mib: 768)

    scheduler =
      Scheduler.start(owner, opts, provider: RunnerFixture.provider(), executor: executor)

    pid = scheduler.pid
    command = Blitz.command(id: "command", command: "fixture", resources: [memory_mib: 384])
    a = make_ref()
    b = make_ref()
    c = make_ref()

    try do
      :ok =
        Scheduler.submit_many(scheduler, [
          {a, %{command: command}},
          {b, job(owner, "local")},
          {c, job(owner, "queued")}
        ])

      assert_receive {:entered, "command", active}, 30_000
      assert_receive {:entered, "local", local}, 30_000
      :ok = Scheduler.fail_fast(scheduler)
      assert_receive {:completed, ^pid, ^c, :canceled}, 30_000
      assert_receive {:completed, ^pid, ^b, :canceled}, 30_000
      refute Process.alive?(local)
      assert Process.alive?(active)
      refute_received {:entered, "queued", _}
      Scheduler.acknowledge(scheduler, c)
      Scheduler.acknowledge(scheduler, b)
      send(active, :release)
      assert_receive {:completed, ^pid, ^a, {:ok, %{exit_code: 0}}}, 30_000
      Scheduler.acknowledge(scheduler, a)
    after
      Scheduler.close(scheduler)
    end
  end

  defp guarded_job(parent) do
    %{
      id: "guarded",
      resources: %{cpu: 1, memory_mib: 384},
      work: fn ->
        context = Process.get({ProcessExecution, :cleanup_context})

        Cleanup.start(context, fn owner, owner_ref, coordinator_ref ->
          guarded_cleanup(parent, owner, owner_ref, coordinator_ref)
        end)

        receive do
          :finish -> :done
        end
      end
    }
  end

  defp guarded_cleanup(parent, owner, owner_ref, coordinator_ref) do
    send(parent, {:guarded, owner, self()})

    receive do
      {:DOWN, ref, :process, _pid, _reason} when ref in [owner_ref, coordinator_ref] -> :ok
    after
      30_000 -> exit(:gate_timeout)
    end

    send(parent, {:cleaning, self()})

    receive do
      :release -> :ok
    after
      30_000 -> exit(:gate_timeout)
    end
  end

  test "canceled work retains capacity through independently owned cleanup" do
    scheduler = Scheduler.start(self(), @quiet, provider: RunnerFixture.provider())
    pid = scheduler.pid
    a = make_ref()
    b = make_ref()

    try do
      :ok = Scheduler.submit(scheduler, a, guarded_job(self()))
      assert_receive {:guarded, worker, guard}, 30_000
      worker_ref = Process.monitor(worker)
      :ok = Scheduler.submit(scheduler, b, job(self(), "successor"))
      :ok = Scheduler.cancel(scheduler, a)
      assert_receive {:cleaning, ^guard}, 30_000
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, _reason}, 30_000
      refute_received {:completed, ^pid, ^a, _}
      refute_received {:entered, "successor", _}
      send(guard, :release)
      assert_receive {:completed, ^pid, ^a, :canceled}, 30_000
      refute Process.alive?(guard)
      Scheduler.acknowledge(scheduler, a)
      assert_receive {:entered, "successor", next}, 30_000
      send(next, :release)
      assert_receive {:completed, ^pid, ^b, {:ok, "successor"}}, 30_000
      Scheduler.acknowledge(scheduler, b)
    after
      Scheduler.close(scheduler)
    end
  end

  test "invocation owner death keeps the cleanup registry until resources settle" do
    parent = self()

    {owner, owner_ref} =
      spawn_monitor(fn ->
        scheduler = Scheduler.start(self(), @quiet, provider: RunnerFixture.provider())
        send(parent, {:scheduler, scheduler.pid})
        :ok = Scheduler.submit(scheduler, make_ref(), guarded_job(parent))

        receive do
          :stop -> Scheduler.close(scheduler)
        end
      end)

    assert_receive {:scheduler, scheduler}, 30_000
    assert_receive {:guarded, worker, guard}, 30_000
    scheduler_ref = Process.monitor(scheduler)
    worker_ref = Process.monitor(worker)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, 30_000
    assert_receive {:cleaning, ^guard}, 30_000
    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _reason}, 30_000
    assert Process.alive?(scheduler)
    send(guard, :release)
    assert_receive {:DOWN, ^scheduler_ref, :process, ^scheduler, :normal}, 30_000
    refute Process.alive?(guard)
  end

  test "owner death cancels a monitored local job and the scheduler" do
    parent = self()

    {owner, monitor} =
      spawn_monitor(fn ->
        scheduler = Scheduler.start(self(), @quiet, provider: RunnerFixture.provider())
        send(parent, {:scheduler, scheduler.pid})
        :ok = Scheduler.submit(scheduler, make_ref(), job(parent, "owned"))

        receive do
          :stop -> Scheduler.close(scheduler)
        end
      end)

    assert_receive {:scheduler, scheduler}, 30_000
    assert_receive {:entered, "owned", worker}, 30_000
    scheduler_monitor = Process.monitor(scheduler)
    worker_monitor = Process.monitor(worker)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}, 30_000
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _}, 30_000
    assert_receive {:DOWN, ^scheduler_monitor, :process, ^scheduler, _}, 30_000
  end
end
