defmodule Blitz.ElasticCPUTest do
  use ExUnit.Case, async: true

  alias Blitz.{ElasticCPU, Resources}

  defp sample(at, overrides \\ %{}) do
    Map.merge(
      %{
        status: :ok,
        observed_at: at,
        scope: :fixture,
        kind: :cgroup,
        capacity_millicpus: 3000,
        cpu: %{usage_usec: at * 600},
        pressure: %{
          cpu: %{some: 0, full: nil},
          memory: %{some: 0, full: 0},
          io: %{some: 0, full: 0}
        },
        events: %{high: 0, oom: 0, oom_kill: 0},
        throttling: %{nr_throttled: 0, throttled_usec: 0}
      },
      overrides
    )
  end

  defp confirmed(capacity \\ 3000) do
    Enum.reduce(
      [0, 1000, 2000],
      ElasticCPU.new(),
      &ElasticCPU.observe(&2, sample(&1, %{capacity_millicpus: capacity}), &1)
    )
  end

  test "two complete fresh intervals allow one extra candidate with positive nominal free CPU" do
    state = ElasticCPU.new() |> ElasticCPU.observe(sample(0), 0)
    budget = %{cpu_millicpus: 3000, explicit_cpu_millicpus: nil}
    refute ElasticCPU.eligible?(state, budget, 2000, 2000, 0, true, false, 1)
    state = ElasticCPU.observe(state, sample(1000), 1000)
    assert state.confirmations == 1
    refute ElasticCPU.eligible?(state, budget, 2000, 2000, 1000, true, false, 1)
    state = ElasticCPU.observe(state, sample(2000), 2000)
    assert state.confirmations == 2
    assert ElasticCPU.eligible?(state, budget, 2000, 2000, 2000, true, false, 1)
    state = ElasticCPU.launched(state, 2000)
    refute ElasticCPU.eligible?(state, budget, 2000, 2000, 2000, true, false, 1)
    assert state.sample == nil
    assert state.confirmations == 0
  end

  test "envelope prevents equal-weight jobs on one and two CPU capacity" do
    for {nominal, weight, demand, expected} <- [
          {1000, 1000, 1000, false},
          {2000, 2000, 2000, false},
          {2000, 2000, 1000, true},
          {3000, 2000, 2000, true}
        ] do
      assert ElasticCPU.eligible?(
               confirmed(nominal),
               %{cpu_millicpus: nominal, explicit_cpu_millicpus: nil},
               weight,
               demand,
               2000,
               true,
               false,
               1
             ) == expected
    end
  end

  test "memory, adverse pressure, explicit CPU ceiling, stale signals and no active child dominate" do
    state = confirmed()
    budget = %{cpu_millicpus: 3000, explicit_cpu_millicpus: nil}
    refute ElasticCPU.eligible?(state, budget, 2000, 2000, 2000, false, false, 1)
    refute ElasticCPU.eligible?(state, budget, 2000, 2000, 2000, true, true, 1)

    refute ElasticCPU.eligible?(
             state,
             %{budget | explicit_cpu_millicpus: 10_000},
             2000,
             2000,
             2000,
             true,
             false,
             1
           )

    refute ElasticCPU.eligible?(state, budget, 2000, 2000, 4001, true, false, 1)
    refute ElasticCPU.eligible?(state, budget, 2000, 2000, 1999, true, false, 1)
    refute ElasticCPU.eligible?(state, budget, 2000, 2000, 2000, true, false, 0)
  end

  test "CPU full is optional and unused while memory and IO full are mandatory" do
    assert {:ok, %{cpu_some: +0.0}} = ElasticCPU.interval(sample(0), sample(1000))
    assert Resources.psi("some avg10=0.00 total=9\n", false) == %{some: 9, full: nil}
    assert Resources.psi("some avg10=0.00 total=9\n") == nil
    assert Resources.psi("some total=9\nfull total=2\n") == %{some: 9, full: 2}
  end

  test "busy, throttle, event or pressure changes reset confirmation immediately" do
    changes = [
      %{cpu: %{usage_usec: 9_000_000}},
      %{throttling: %{nr_throttled: 1, throttled_usec: 10}},
      %{events: %{high: 1, oom: 0, oom_kill: 0}},
      %{
        pressure: %{
          cpu: %{some: 50_001, full: nil},
          memory: %{some: 0, full: 0},
          io: %{some: 0, full: 0}
        }
      },
      %{
        pressure: %{
          cpu: %{some: 0, full: nil},
          memory: %{some: 0, full: 1},
          io: %{some: 0, full: 0}
        }
      },
      %{
        pressure: %{
          cpu: %{some: 0, full: nil},
          memory: %{some: 0, full: 0},
          io: %{some: 50_001, full: 0}
        }
      }
    ]

    Enum.each(changes, fn change ->
      state = ElasticCPU.observe(confirmed(), sample(3000, change), 3000)
      assert state.confirmations == 0
      assert state.reason == :pressure_or_busy
    end)
  end

  test "counter resets, changed scopes and long sample gaps never bank credit" do
    state = ElasticCPU.observe(confirmed(), sample(3000, %{cpu: %{usage_usec: 0}}), 3000)
    assert state.confirmations == 0
    state = ElasticCPU.observe(confirmed(), sample(3000, %{scope: :other}), 3000)
    assert state.reason == :scope_changed
    state = ElasticCPU.observe(confirmed(), sample(5001), 5001)
    assert state.reason == :stale_interval

    assert %{confirmations: 0, sample: nil} =
             ElasticCPU.observe(confirmed(), %{status: :unknown, reason: :unreadable}, 3000)
  end

  test "host utilization excludes guest double counting and counts iowait as nonbusy" do
    assert {:ok, %{total: 100, busy: 50}} = Resources.proc_cpu("cpu 20 5 15 40 10 5 5 0 99 99\n")
    assert {:error, :invalid_cpu_stat} = Resources.proc_cpu("cpu 1 x 2 3\n")
  end

  test "malformed, negative and future observations reset rather than granting or raising" do
    samples = [
      %{status: :ok},
      sample(3000, %{pressure: %{}}),
      sample(3000, %{events: %{high: -1}}),
      sample(3000, %{throttling: %{bad: "zero"}}),
      sample(3000, %{cpu: %{usage_usec: -1}}),
      sample(4000)
    ]

    Enum.each(samples, fn observation ->
      state = ElasticCPU.observe(confirmed(), observation, 3000)
      assert state.confirmations == 0
      assert state.sample == nil
    end)

    assert {:error, :malformed} = ElasticCPU.interval(sample(0), %{status: :ok})

    assert {:error, :malformed} =
             ElasticCPU.interval(sample(0, %{events: %{bad: -1}}), sample(1000))
  end

  test "ambiguous or malformed counter text never becomes healthy pressure evidence" do
    for text <- [
          "some total=0 total=1\nfull total=0\n",
          "some total=0\nsome total=0\nfull total=0\n",
          "some total=-1\nfull total=0\n",
          "some total=0\nfull total=invalid\n"
        ] do
      assert Resources.psi(text) == nil
    end

    assert Resources.psi("some total=3\nfull total=invalid\n", false) == %{some: 3, full: nil}

    assert Resources.counters("high 0\noom 0\noom_kill 0\n") ==
             %{"high" => 0, "oom" => 0, "oom_kill" => 0}

    for text <- ["high 0\nhigh 0\n", "high invalid\n", "high -1\n", "high 0 extra\n"] do
      assert Resources.counters(text) == %{}
    end
  end
end
