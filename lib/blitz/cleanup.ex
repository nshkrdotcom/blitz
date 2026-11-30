defmodule Blitz.Cleanup do
  @moduledoc false

  # The worker registers its guardian before allowing any external resource to
  # be created. Once that worker has stopped, no new live resource can appear
  # outside the registry. The guardian independently monitors both owners.
  def start(context, work) do
    owner = self()
    coordinator = if context, do: context.coordinator

    {guard, monitor} =
      spawn_monitor(fn -> await_start(owner, coordinator, work) end)

    message = if register(context, owner, guard), do: :start, else: :cancel
    send(guard, {message, owner})
    {guard, monitor}
  end

  defp register(nil, _owner, _guard), do: true

  defp register(context, owner, guard) do
    :ets.insert(context.registry, {{:guard, owner}, guard, :guard})
  rescue
    ArgumentError -> false
  end

  defp await_start(owner, coordinator, work) do
    owner_ref = Process.monitor(owner)
    coordinator_ref = if coordinator, do: Process.monitor(coordinator)

    receive do
      {:start, ^owner} ->
        if Process.alive?(owner) and (is_nil(coordinator) or Process.alive?(coordinator)),
          do: work.(owner, owner_ref, coordinator_ref)

      {:cancel, ^owner} ->
        :ok

      {:DOWN, ref, :process, _pid, _reason} when ref in [owner_ref, coordinator_ref] ->
        :ok
    end
  end
end
