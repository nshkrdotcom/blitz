defmodule Blitz.TestSupport.RunnerFixture do
  @moduledoc false

  alias Blitz.Runner

  # A stable nominal budget and sample for admission tests. The default
  # executor remains the real OS process executor; only capacity is supplied.
  def provider(cpu \\ 4000, memory \\ 4096) do
    %{
      detect: fn ceilings ->
        explicit_cpu = if ceilings[:cpu], do: ceilings[:cpu] * 1000
        nominal = min(cpu, explicit_cpu || cpu)
        explicit_memory = ceilings[:memory_mib]

        %{
          cpu_millicpus: nominal,
          detected_cpu_millicpus: cpu,
          explicit_cpu_millicpus: explicit_cpu,
          explicit_memory_mib: explicit_memory,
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
      end,
      sample: fn budget, _options ->
        %{
          budget.initial_sample
          | observed_at: System.monotonic_time(:millisecond),
            id: make_ref()
        }
      end,
      elastic_sample: fn _budget -> raise "unexpected elastic pressure probe" end
    }
  end

  def run(stages, opts \\ []) do
    case Runner.run_with_adapter(stages, opts, nil, %{}, provider: provider()) do
      {:ok, grouped, _outcomes} -> {:ok, grouped}
      {:error, error, grouped, _outcomes} -> {:error, error, grouped}
    end
  end
end
