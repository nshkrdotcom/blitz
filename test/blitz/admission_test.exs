defmodule Blitz.AdmissionTest do
  use ExUnit.Case, async: true

  alias Blitz.{Admission, MemoryWait, Resources}

  defp budget(overrides \\ %{}),
    do:
      Map.merge(
        %{
          cpu_millicpus: 4000,
          explicit_memory_mib: nil,
          physical_memory_mib: 10_000,
          usable_physical_memory_mib: 8500
        },
        overrides
      )

  defp sample(id, headroom, extra \\ %{}),
    do:
      Map.merge(
        %{status: :ok, headroom_mib: headroom, observed_at: id * 1000, id: id, scope: :fixture},
        extra
      )

  test "fresh headroom avoids charging observed allocations twice while retaining full peaks" do
    budget = budget()
    state = Admission.new(budget) |> Admission.observe(sample(0, 2550), 0, 0)
    state = state |> Admission.debit(768) |> Admission.debit(768)
    assert {:ok, 1014} = Admission.available(state, budget, 1536, 2)
    state = Admission.observe(state, sample(1, 1244), 1536, 2)
    assert state.baseline == 2550
    assert state.debit == 0
    assert Admission.fits?(768, state, budget, 1536, 2)
    refute Admission.fits?(768, %{state | mode: :strict}, budget, 1536, 2)
    assert {:ok, 0} = Admission.available(%{state | mode: :strict}, budget, 1536, 2)
  end

  test "baseline rises on recovery, live drops block, and draining requires a new sample" do
    budget = budget()
    state = Admission.new(budget) |> Admission.observe(sample(0, 2000), 0, 0)
    state = Admission.debit(state, 1000)
    state = Admission.observe(state, sample(1, 8000), 1000, 1)
    assert {:ok, 7000} = Admission.available(state, budget, 1000, 1)
    state = Admission.observe(state, sample(2, 200), 1000, 1)
    assert state.baseline == 8000
    refute Admission.fits?(300, state, budget, 1000, 1)
    state = Admission.observe(state, sample(3, 1200), 0, 0)
    assert state.baseline == 1200
    assert {:ok, 1200} = Admission.available(state, budget, 0, 0)
  end

  test "cached observations retain debit across passes and a completed reservation" do
    budget = budget()
    observation = sample(0, 1000)
    state = Admission.new(budget) |> Admission.observe(observation, 0, 0) |> Admission.debit(700)
    state = Admission.observe(state, observation, 0, 0)
    assert state.debit == 700
    assert {:ok, 300} = Admission.available(state, budget, 0, 0)
    refute Admission.fits?(400, state, budget, 0, 0)
    assert %{debit: 0, baseline: 1000} = Admission.observe(state, sample(1, 1000), 0, 0)
  end

  test "explicit, physical and usable bounds have distinct precedence without clamping" do
    budget =
      budget(%{
        explicit_memory_mib: 1000,
        physical_memory_mib: 1700,
        usable_physical_memory_mib: 1445
      })

    state = Admission.new(budget) |> Admission.observe(sample(0, 1445), 0, 0)

    assert {:error, :explicit_memory_ceiling, message} =
             Admission.feasibility(1536, budget, state)

    assert message =~ "exceeds budget"
    budget = %{budget | explicit_memory_mib: nil}

    assert {:error, :estimated_memory_infeasible, message} =
             Admission.feasibility(1536, budget, state)

    assert message =~ "reserve-adjusted"

    assert {:error, :estimated_memory_infeasible, message} =
             Admission.feasibility(1800, budget, state)

    assert message =~ "physical bound"
    unknown = Admission.new(budget)
    assert :ok = Admission.feasibility(1536, budget, unknown)
    assert {:ok, 1700} = Admission.available(unknown, budget, 0, 0)
  end

  test "usable physical maximum rounds from exact bytes" do
    bytes = 10 * 1_048_576 + 900_000
    assert Resources.reserve(bytes) == div(bytes * 85, 100 * 1_048_576)
    assert Resources.reserve(bytes) != div(div(bytes, 1_048_576) * 85, 100)
    assert Resources.reserve(0) == 0
    assert Resources.reserve(nil) == nil
  end

  test "initial unknown allows serial or explicit fallback, then-known loss holds" do
    budget = budget()
    unknown = %{status: :unknown, required?: false}
    state = Admission.new(budget) |> Admission.observe(unknown, 0, 0)
    assert Admission.fits?(500, state, budget, 0, 0)
    refute Admission.fits?(500, state, budget, 500, 1)
    explicit = %{budget | explicit_memory_mib: 1500}
    assert Admission.fits?(500, state, explicit, 500, 1)
    state = Admission.observe(state, sample(1, 3000), 500, 1)
    state = Admission.observe(state, unknown, 500, 1)
    assert state.degraded?
    assert {:hold, :telemetry} = Admission.available(state, explicit, 500, 1)
    state = Admission.observe(state, sample(2, 4000), 500, 1)
    refute state.degraded?
    assert state.debit == 0
    assert Admission.fits?(500, state, explicit, 500, 1)
  end

  test "unreadable required limit holds even before a first successful observation" do
    budget = budget(%{explicit_memory_mib: 3000})
    state = Admission.new(budget) |> Admission.observe(%{status: :unknown, required?: true}, 0, 0)
    assert {:hold, :telemetry} = Admission.available(state, budget, 0, 0)
  end

  test "adverse event latches strict accounting until that signal is reliably healthy" do
    budget = budget()
    pressure = fn at, events -> %{scope: :fixture, at: at, events: events, psi: nil} end

    state =
      Admission.new(budget)
      |> Admission.observe(sample(0, 3000, %{memory_pressure: pressure.(0, %{high: 0})}), 0, 0)

    state =
      Admission.observe(
        state,
        sample(1, 2200, %{memory_pressure: pressure.(1000, %{high: 1})}),
        1536,
        2
      )

    assert Admission.strict?(state)
    refute Admission.fits?(768, state, budget, 1536, 2)

    state =
      Admission.observe(state, sample(2, 2200, %{memory_pressure: pressure.(2000, nil)}), 1536, 2)

    assert Admission.strict?(state)

    state =
      Admission.observe(
        state,
        sample(3, 2200, %{memory_pressure: pressure.(3000, %{high: 1})}),
        1536,
        2
      )

    refute Admission.strict?(state)
    assert Admission.fits?(768, state, budget, 1536, 2)
  end

  test "memory PSI full or more than one percent some engages strict fallback" do
    budget = budget()

    pressure = fn at, some, full ->
      %{scope: :fixture, at: at, events: %{}, psi: %{at: at, some: some, full: full}}
    end

    state =
      Admission.new(budget)
      |> Admission.observe(sample(0, 3000, %{memory_pressure: pressure.(0, 0, 0)}), 0, 0)

    state =
      Admission.observe(
        state,
        sample(1, 2000, %{memory_pressure: pressure.(1000, 10_001, 0)}),
        1000,
        1
      )

    assert state.adverse?

    state =
      Admission.observe(
        state,
        sample(2, 2000, %{memory_pressure: pressure.(2000, 10_001, 1)}),
        1000,
        1
      )

    assert state.adverse?

    state =
      Admission.observe(
        state,
        sample(3, 2000, %{memory_pressure: pressure.(3000, 10_001, 1)}),
        1000,
        1
      )

    refute state.adverse?
  end

  test "one retry allowance charges only empty-active waiting and never resets per launch" do
    state = MemoryWait.new(1000) |> MemoryWait.update(0, true, 0)
    assert state.next_at == 250
    state = MemoryWait.charge(state, 250)
    assert state.used == 250
    state = MemoryWait.retried(state, 250)
    assert state.next_at == 750
    state = MemoryWait.recovered(state, 250)
    assert state.used == 250
    state = MemoryWait.update(state, 1000, true, 1) |> MemoryWait.update(9000, true, 0)
    assert state.used == 250
    refute MemoryWait.exhausted?(state, 9749)
    assert MemoryWait.exhausted?(state, 9750)
    state = MemoryWait.recovered(state, 9750)
    assert state.used == 1000
    assert MemoryWait.exhausted?(state, 20_000)
    assert MemoryWait.exhausted?(MemoryWait.new(0), 0)
  end

  test "backoff caps at two seconds and wide CPU demands clamp per command" do
    state =
      Enum.reduce([250, 750, 1750, 3750], MemoryWait.new(15_000), fn time, state ->
        MemoryWait.retried(state, time)
      end)

    assert state.backoff == 2000
    assert Admission.effective_cpu(4, 250) == 250
    assert Admission.effective_cpu(2, 3900) == 2000
    assert Admission.free_cpu(2000, 3000) == 0
  end
end
