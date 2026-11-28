defmodule Blitz.ElasticCPU do
  @moduledoc false

  @interval 1000
  @freshness 2000

  def new,
    do: %{
      sample: nil,
      confirmations: 0,
      last_launch: nil,
      next_at: nil,
      reason: :unconfirmed,
      utilization: nil
    }

  def launched(state, now),
    do: %{
      state
      | sample: nil,
        confirmations: 0,
        last_launch: now,
        next_at: now + @interval,
        reason: :launch,
        utilization: nil
    }

  def observe(state, sample, now) do
    cond do
      not is_map(sample) ->
        reset(state, :malformed, now)

      Map.get(sample, :status) != :ok ->
        reset(state, Map.get(sample, :reason, :unknown), now)

      not valid_sample?(sample) ->
        reset(state, :malformed, now)

      sample.observed_at > now ->
        reset(state, :future_timestamp, now)

      now - sample.observed_at > @freshness ->
        reset(state, :stale, now)

      true ->
        observe_valid(state, sample, now)
    end
  end

  defp observe_valid(state, sample, now) do
    cond do
      is_nil(state.sample) ->
        baseline(state, sample, now)

      sample.scope != state.sample.scope ->
        baseline(state, sample, now, :scope_changed)

      sample.capacity_millicpus != state.sample.capacity_millicpus ->
        baseline(state, sample, now, :capacity_changed)

      sample.observed_at - state.sample.observed_at > @freshness ->
        baseline(state, sample, now, :stale_interval)

      sample.observed_at - state.sample.observed_at < @interval ->
        if sample.observed_at <= state.sample.observed_at,
          do: baseline(state, sample, now, :nonincreasing_time),
          else: state

      true ->
        confirm(state, sample, now)
    end
  end

  defp confirm(state, sample, now) do
    case interval(state.sample, sample) do
      {:ok, utilization} ->
        healthy? = healthy?(utilization)

        %{
          state
          | sample: sample,
            confirmations: if(healthy?, do: state.confirmations + 1, else: 0),
            next_at: now + @interval,
            reason: if(healthy?, do: :healthy, else: :pressure_or_busy),
            utilization: utilization
        }

      {:error, reason} ->
        baseline(state, sample, now, reason)
    end
  end

  defp healthy?(utilization) do
    utilization.busy < 0.70 and utilization.cpu_some <= 0.05 and
      utilization.memory_some <= 0.01 and utilization.io_some <= 0.05 and
      utilization.memory_full == 0 and utilization.io_full == 0 and
      utilization.events == 0 and utilization.throttling == 0
  end

  def eligible?(state, budget, weight, demand, now, memory_ok?, adverse?, active) do
    is_nil(budget.explicit_cpu_millicpus) and memory_ok? and not adverse? and active > 0 and
      demand > max(0, budget.cpu_millicpus - weight) and
      weight + demand <= envelope(budget.cpu_millicpus) and
      confirmed?(state, budget, now)
  end

  defp confirmed?(state, budget, now) do
    state.confirmations >= 2 and not is_nil(state.sample) and
      state.sample.observed_at <= now and now - state.sample.observed_at <= @freshness and
      state.sample.capacity_millicpus ==
        Map.get(budget, :detected_cpu_millicpus, budget.cpu_millicpus) and
      state.sample.observed_at >= (state.last_launch || state.sample.observed_at)
  end

  def envelope(nominal), do: div(nominal * 3, 2)
  def due?(%{next_at: nil}, _now), do: true
  def due?(state, now), do: now >= state.next_at

  def suspend(state),
    do: %{state | sample: nil, confirmations: 0, next_at: nil, reason: :not_needed}

  defp baseline(state, sample, now, reason \\ :baseline),
    do: %{
      state
      | sample: sample,
        confirmations: 0,
        next_at: now + @interval,
        reason: reason,
        utilization: nil
    }

  defp reset(state, reason, now),
    do: %{
      state
      | sample: nil,
        confirmations: 0,
        next_at: now + @interval,
        reason: reason,
        utilization: nil
    }

  @doc false
  def interval(before, after_sample) do
    if valid_sample?(before) and valid_sample?(after_sample),
      do: valid_interval(before, after_sample),
      else: {:error, :malformed}
  end

  defp valid_interval(before, after_sample) do
    elapsed = (after_sample.observed_at - before.observed_at) * 1000

    with true <-
           elapsed > 0 and before.scope == after_sample.scope and
             before.kind == after_sample.kind and
             before.capacity_millicpus == after_sample.capacity_millicpus,
         {:ok, busy} <- busy(before, after_sample, elapsed),
         {:ok, cpu_some} <- delta(before.pressure.cpu.some, after_sample.pressure.cpu.some),
         {:ok, memory_some} <-
           delta(before.pressure.memory.some, after_sample.pressure.memory.some),
         {:ok, memory_full} <-
           delta(before.pressure.memory.full, after_sample.pressure.memory.full),
         {:ok, io_some} <- delta(before.pressure.io.some, after_sample.pressure.io.some),
         {:ok, io_full} <- delta(before.pressure.io.full, after_sample.pressure.io.full),
         {:ok, events} <- counter_delta(before.events, after_sample.events),
         {:ok, throttling} <- counter_delta(before.throttling, after_sample.throttling) do
      {:ok,
       %{
         busy: busy,
         cpu_some: cpu_some / elapsed,
         memory_some: memory_some / elapsed,
         memory_full: memory_full,
         io_some: io_some / elapsed,
         io_full: io_full,
         events: events,
         throttling: throttling
       }}
    else
      _ -> {:error, :counter_or_scope_reset}
    end
  end

  defp busy(%{kind: :host} = before, after_sample, _elapsed) do
    with {:ok, total} <- delta(before.cpu.total, after_sample.cpu.total),
         true <- total > 0,
         {:ok, busy} <- delta(before.cpu.busy, after_sample.cpu.busy) do
      {:ok, busy / total}
    else
      _ -> {:error, :invalid_cpu_delta}
    end
  end

  defp busy(%{kind: :cgroup} = before, after_sample, elapsed) do
    with {:ok, usage} <- delta(before.cpu.usage_usec, after_sample.cpu.usage_usec),
         true <- after_sample.capacity_millicpus > 0 do
      {:ok, usage * 1000 / (elapsed * after_sample.capacity_millicpus)}
    else
      _ -> {:error, :invalid_cpu_delta}
    end
  end

  defp delta(before, after_value)
       when is_integer(before) and is_integer(after_value) and
              before >= 0 and after_value >= before,
       do: {:ok, after_value - before}

  defp delta(_before, _after_value), do: {:error, :counter_reset}

  defp counter_delta(before, after_map) when is_map(before) and is_map(after_map) do
    if MapSet.new(Map.keys(before)) == MapSet.new(Map.keys(after_map)) and
         Enum.all?(before, fn {key, value} ->
           is_integer(value) and value >= 0 and
             is_integer(after_map[key]) and after_map[key] >= value
         end) do
      {:ok, Enum.reduce(before, 0, fn {key, value}, total -> total + after_map[key] - value end)}
    else
      {:error, :counter_reset}
    end
  end

  defp counter_delta(_before, _after_map), do: {:error, :unavailable}

  defp valid_sample?(%{
         status: :ok,
         observed_at: at,
         scope: scope,
         capacity_millicpus: capacity,
         kind: kind,
         cpu: cpu,
         pressure: %{cpu: cpu_psi, memory: memory_psi, io: io_psi},
         events: events,
         throttling: throttling
       }) do
    is_integer(at) and not is_nil(scope) and is_integer(capacity) and capacity > 0 and
      valid_cpu?(kind, cpu) and valid_pressure?(cpu_psi, memory_psi, io_psi) and
      valid_counters?(events) and valid_counters?(throttling)
  end

  defp valid_sample?(_sample), do: false

  defp valid_pressure?(cpu, memory, io),
    do: valid_psi?(cpu, false) and valid_psi?(memory, true) and valid_psi?(io, true)

  defp valid_cpu?(:host, %{total: total, busy: busy}),
    do: is_integer(total) and is_integer(busy) and total >= 0 and busy >= 0 and busy <= total

  defp valid_cpu?(:cgroup, %{usage_usec: value}), do: is_integer(value) and value >= 0
  defp valid_cpu?(_kind, _cpu), do: false

  defp valid_psi?(%{some: some} = psi, full?),
    do:
      is_integer(some) and some >= 0 and
        (not full? or (is_integer(psi[:full]) and psi[:full] >= 0))

  defp valid_psi?(_psi, _full?), do: false

  defp valid_counters?(values) when is_map(values),
    do: Enum.all?(values, fn {_key, value} -> is_integer(value) and value >= 0 end)

  defp valid_counters?(_values), do: false
end
