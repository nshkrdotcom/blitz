defmodule Blitz.Admission do
  @moduledoc false

  # All values are advisory MiB commitments. Live headroom H already excludes
  # observed usage; R retains full peaks and D debits each observation exactly once.
  def new(budget, mode \\ :dynamic) do
    %{
      baseline: nil,
      headroom: nil,
      sample_id: nil,
      sample_at: nil,
      scope: nil,
      debit: 0,
      seen?: false,
      degraded?: false,
      required?: false,
      adverse?: false,
      pressure: nil,
      pressure_adverse: MapSet.new(),
      mode: mode,
      usable_physical: budget.usable_physical_memory_mib
    }
  end

  def observe(state, %{status: :ok, headroom_mib: headroom} = sample, reserved, active)
      when is_integer(headroom) and headroom >= 0 do
    id = Map.get(sample, :id, {sample.scope, sample.observed_at})
    fresh? = id != state.sample_id
    scope_changed? = not is_nil(state.scope) and state.scope != sample.scope
    usable = Map.get(sample, :usable_physical_memory_mib, state.usable_physical)

    baseline = state |> baseline(headroom, active, fresh?, scope_changed?) |> min_usable(usable)
    pressure = if fresh?, do: pressure_state(state, sample), else: state

    %{
      pressure
      | baseline: baseline,
        headroom: headroom,
        sample_id: id,
        sample_at: sample.observed_at,
        scope: sample.scope,
        debit: if(fresh?, do: 0, else: state.debit),
        seen?: true,
        degraded?: false,
        required?: false,
        usable_physical: usable
    }
    |> Map.put(:reserved_at_observation, reserved)
  end

  def observe(state, sample, _reserved, _active) do
    %{
      state
      | headroom: nil,
        degraded?: state.seen? or Map.get(sample, :required?, false),
        required?: Map.get(sample, :required?, false)
    }
  end

  defp baseline(state, headroom, _active, false, _changed), do: state.baseline || headroom
  defp baseline(_state, headroom, 0, true, _changed), do: headroom
  defp baseline(_state, headroom, _active, true, true), do: headroom
  defp baseline(%{baseline: nil}, headroom, _active, true, false), do: headroom
  defp baseline(state, headroom, _active, true, false), do: max(state.baseline, headroom)

  defp min_usable(baseline, nil), do: baseline
  defp min_usable(baseline, usable), do: min(baseline, usable)

  def feasibility(demand, budget, state) do
    cond do
      exceeds?(demand, budget.explicit_memory_mib) ->
        {:error, :explicit_memory_ceiling,
         "declared memory demand (#{demand} MiB) exceeds budget (#{budget.explicit_memory_mib} MiB)"}

      exceeds?(demand, budget.physical_memory_mib) ->
        {:error, :estimated_memory_infeasible,
         "declared memory estimate (#{demand} MiB) exceeds detected physical bound (#{budget.physical_memory_mib} MiB); this is an estimate, not a measured peak"}

      state.seen? and exceeds?(demand, state.usable_physical) ->
        {:error, :estimated_memory_infeasible,
         "declared memory estimate (#{demand} MiB) exceeds reserve-adjusted physical maximum (#{state.usable_physical} MiB)"}

      true ->
        :ok
    end
  end

  def available(%{headroom: headroom} = state, budget, reserved, _active)
      when is_integer(headroom) do
    terms = [
      state.baseline - reserved,
      subtract(budget.explicit_memory_mib, reserved),
      subtract(state.usable_physical, reserved),
      headroom - state.debit
    ]

    terms = if strict?(state), do: [headroom - reserved | terms], else: terms
    {:ok, max(0, minimum(terms))}
  end

  def available(%{degraded?: true}, _budget, _reserved, _active), do: {:hold, :telemetry}

  def available(_state, %{explicit_memory_mib: limit} = budget, reserved, _active)
      when is_integer(limit) do
    {:ok, max(0, minimum([limit - reserved, subtract(budget.physical_memory_mib, reserved)]))}
  end

  def available(_state, budget, _reserved, 0), do: {:ok, budget.physical_memory_mib || :infinity}
  def available(_state, _budget, _reserved, _active), do: {:hold, :memory}

  def fits?(demand, state, budget, reserved, active) do
    case available(state, budget, reserved, active) do
      {:ok, :infinity} -> true
      {:ok, available} -> demand <= available
      {:hold, _} -> false
    end
  end

  def debit(%{headroom: value} = state, demand) when is_integer(value),
    do: %{state | debit: state.debit + demand}

  def debit(state, _demand), do: state
  def strict?(state), do: state.mode == :strict or state.adverse?
  def effective_cpu(declared, nominal), do: min(declared * 1000, nominal)
  def free_cpu(nominal, weight), do: max(0, nominal - weight)

  def observe_pressure(state, pressure), do: pressure_state(state, %{memory_pressure: pressure})

  defp pressure_state(state, sample) do
    current = Map.get(sample, :memory_pressure)
    previous = state.pressure

    cond do
      not valid_pressure?(current) ->
        state

      not valid_pressure?(previous) ->
        %{state | pressure: current}

      current.scope != previous.scope ->
        %{state | pressure: current}

      current.at < previous.at ->
        state

      true ->
        update_pressure(state, previous, current)
    end
  end

  defp update_pressure(state, previous, current) do
    adverse =
      Enum.reduce([:events, :psi], state.pressure_adverse, fn signal, acc ->
        case pressure_signal(signal, previous, current) do
          :adverse -> MapSet.put(acc, signal)
          :healthy -> MapSet.delete(acc, signal)
          :unknown -> acc
        end
      end)

    %{
      state
      | pressure: merge_pressure(previous, current),
        pressure_adverse: adverse,
        adverse?: MapSet.size(adverse) > 0
    }
  end

  defp valid_pressure?(%{scope: scope, at: at}), do: not is_nil(scope) and is_integer(at)
  defp valid_pressure?(_pressure), do: false

  # Keep an unreadable signal's previous baseline, and its adverse latch. A
  # subsequent reliable observation is required to clear that signal's latch.
  defp merge_pressure(previous, current) do
    Enum.reduce([:events, :psi], current, fn key, acc ->
      if is_nil(Map.get(current, key)), do: Map.put(acc, key, Map.get(previous, key)), else: acc
    end)
  end

  defp pressure_signal(:events, before, after_sample) do
    with old when is_map(old) <- Map.get(before, :events),
         new when is_map(new) <- Map.get(after_sample, :events),
         true <- Enum.sort(Map.keys(old)) == Enum.sort(Map.keys(new)),
         true <-
           Enum.all?(old, fn {key, value} ->
             is_integer(value) and value >= 0 and is_integer(new[key]) and new[key] >= value
           end) do
      cond do
        Enum.any?(old, fn {key, value} -> new[key] > value end) -> :adverse
        after_sample.at > before.at -> :healthy
        true -> :unknown
      end
    else
      _ -> :unknown
    end
  end

  defp pressure_signal(:psi, before, after_sample) do
    with {:ok, old_some, old_full} <- psi_counters(before),
         {:ok, new_some, new_full} <- psi_counters(after_sample),
         previous_at when is_integer(previous_at) <- psi_time(before),
         current_at when is_integer(current_at) <- psi_time(after_sample),
         elapsed_ms = current_at - previous_at,
         true <- elapsed_ms >= 1000,
         true <- new_some >= old_some and new_full >= old_full do
      elapsed = elapsed_ms * 1000

      if (new_some - old_some) * 100 > elapsed or new_full > old_full,
        do: :adverse,
        else: :healthy
    else
      _ -> :unknown
    end
  end

  defp psi_counters(%{psi: %{some: some, full: full}})
       when is_integer(some) and some >= 0 and is_integer(full) and full >= 0,
       do: {:ok, some, full}

  defp psi_counters(_sample), do: :unknown

  defp psi_time(sample), do: Map.get(sample.psi, :at, sample.at)

  defp exceeds?(_value, nil), do: false
  defp exceeds?(value, limit), do: value > limit
  defp subtract(nil, _reserved), do: nil
  defp subtract(value, reserved), do: value - reserved
  defp minimum(values), do: values |> Enum.reject(&is_nil/1) |> Enum.min(fn -> nil end)
end
