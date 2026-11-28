defmodule Blitz.Bench.PolicyMatrix do
  @moduledoc false
  alias Blitz.{Admission, ElasticCPU, Resources}

  def run(output) do
    unless function_exported?(Blitz.Runner, :run_with_adapter, 5),
      do: raise("the synthetic v2 policy matrix must run in the current checkout")

    cases = cpu_cases() ++ memory_cases() ++ elastic_cases()
    File.mkdir_p!(Path.dirname(output))

    Enum.each(cases, fn test ->
      if test.actual != test.expected, do: raise("synthetic matrix failed: #{inspect(test)}")

      record =
        Map.merge(test, %{
          schema: "blitz-policy-matrix-v1",
          measurement: "synthetic",
          physical_measurement: false,
          elapsed_ms: nil,
          elapsed_unavailable_reason:
            "deterministic injected policy values; no physical workload was timed"
        })

      File.write!(output, Blitz.Bench.encode_line(record), [:append])
    end)

    IO.puts(
      "#{length(cases)} deterministic policy cases passed. These are not hardware measurements."
    )
  end

  defp cpu_cases do
    Enum.flat_map(
      [250, 1000, 1500, 1900, 2000, 3000, 3900, 5000, 8000, 32_000, 64_000, 128_000],
      fn capacity ->
        weight = Admission.effective_cpu(1, capacity)
        slots = div(capacity, weight)

        [
          check(
            "nominal_#{capacity}_mcpu",
            %{capacity: capacity, demand: 1000},
            slots * weight <= capacity and (slots + 1) * weight > capacity,
            true
          ),
          check(
            "wide_job_#{capacity}_mcpu",
            %{capacity: capacity, declared_cpu: 256},
            Admission.effective_cpu(256, capacity),
            capacity
          )
        ]
      end
    ) ++
      [
        check(
          "positive_tiny_quota",
          %{quota: 1, period: 100_000},
          Resources.quota_millicpus(1, 100_000),
          1
        ),
        check(
          "parent_scheduler_does_not_cap_detected_cpu",
          %{parent: 1, online: 8},
          Resources.cpu_capacity([8], [], [], 1),
          8000
        )
      ]
  end

  defp memory_cases do
    budget = budget(8000)
    first = sample(2550, 0)
    nominal = Admission.new(budget) |> Admission.observe(first, 0, 0) |> Admission.debit(1536)
    nominal = Admission.observe(nominal, sample(1244, 1), 1536, 2)
    strict = %{nominal | mode: :strict}

    reused =
      Admission.new(budget) |> Admission.observe(sample(4096, 2), 0, 0) |> Admission.debit(2048)

    reused = Admission.observe(reused, sample(4096, 2), 0, 0)
    recovered = Admission.observe(nominal, sample(8192, 3), 1536, 2)
    drained = Admission.observe(recovered, sample(2048, 4), 0, 0)
    lost = Admission.observe(nominal, %{status: :unknown, required?: true}, 0, 0)
    unknown = Admission.new(%{budget | usable_physical_memory_mib: nil})
    impossible_budget = %{budget | physical_memory_mib: 1700, usable_physical_memory_mib: 1445}
    impossible = Admission.new(impossible_budget) |> Admission.observe(sample(1445, 5), 0, 0)

    [
      check(
        "dynamic_late_allocation",
        %{initial_h: 2550, fresh_h: 1244, reserved: 1536, candidate: 768},
        Admission.fits?(768, nominal, budget, 1536, 2),
        true
      ),
      check(
        "strict_late_allocation_comparison",
        %{initial_h: 2550, fresh_h: 1244, reserved: 1536, candidate: 768},
        Admission.fits?(768, strict, budget, 1536, 2),
        false
      ),
      check(
        "reused_sample_debit_survives_completion",
        %{headroom: 4096, completed_commitment: 2048},
        Admission.available(reused, budget, 0, 0),
        {:ok, 2048}
      ),
      check(
        "fresh_headroom_upward_recovery",
        %{fresh_h: 8192, reserved: 1536},
        Admission.available(recovered, budget, 1536, 2),
        {:ok, 6656}
      ),
      check(
        "empty_set_resets_baseline_on_fresh_observation",
        %{fresh_h: 2048},
        drained.baseline,
        2048
      ),
      check(
        "required_telemetry_loss_holds",
        %{},
        Admission.available(lost, budget, 0, 0),
        {:hold, :telemetry}
      ),
      check(
        "unknown_from_start_is_serial",
        %{},
        Admission.available(unknown, budget, 0, 1),
        {:hold, :memory}
      ),
      check(
        "reserve_adjusted_infeasible",
        %{physical: 1700, usable: 1445, demand: 1536},
        elem(Admission.feasibility(1536, impossible_budget, impossible), 1),
        :estimated_memory_infeasible
      )
    ]
  end

  defp elastic_cases do
    confirmed =
      Enum.reduce([0, 1000, 2000], ElasticCPU.new(), fn at, state ->
        ElasticCPU.observe(state, pressure_sample(at, 2000), at)
      end)

    budget = budget(2000)
    allowed = ElasticCPU.eligible?(confirmed, budget, 2000, 1000, 2000, true, false, 2)
    launched = ElasticCPU.launched(confirmed, 2000)

    [
      check(
        "two_healthy_windows_allow_one_extra",
        %{nominal: 2000, active: 2000, candidate: 1000},
        allowed,
        true
      ),
      check(
        "launch_discards_confirmation_credit",
        %{},
        ElasticCPU.eligible?(launched, budget, 2000, 1000, 2000, true, false, 2),
        false
      ),
      check(
        "memory_dominates_elasticity",
        %{},
        ElasticCPU.eligible?(confirmed, budget, 2000, 1000, 2000, false, false, 2),
        false
      ),
      check(
        "explicit_cpu_disables_elasticity",
        %{},
        ElasticCPU.eligible?(
          confirmed,
          %{budget | explicit_cpu_millicpus: 2000},
          2000,
          1000,
          2000,
          true,
          false,
          2
        ),
        false
      ),
      check(
        "one_cpu_cannot_fit_a_second_unit_in_envelope",
        %{nominal: 1000},
        2000 <= ElasticCPU.envelope(1000),
        false
      )
    ]
  end

  defp budget(cpu),
    do: %{
      cpu_millicpus: cpu,
      explicit_cpu_millicpus: nil,
      physical_memory_mib: 16_384,
      usable_physical_memory_mib: 13_926,
      explicit_memory_mib: nil
    }

  defp sample(headroom, at),
    do: %{
      status: :ok,
      headroom_mib: headroom,
      observed_at: at,
      id: at,
      scope: :synthetic,
      required?: false
    }

  defp pressure_sample(at, cpu),
    do: %{
      status: :ok,
      observed_at: at,
      scope: :synthetic,
      capacity_millicpus: cpu,
      kind: :cgroup,
      cpu: %{usage_usec: at * 250},
      pressure: %{cpu: %{some: 0}, memory: %{some: 0, full: 0}, io: %{some: 0, full: 0}},
      events: %{oom: 0, high: 0},
      throttling: %{throttled_usec: 0}
    }

  defp check(name, input, actual, expected),
    do: %{case: name, inputs: input, actual: actual, expected: expected}
end
