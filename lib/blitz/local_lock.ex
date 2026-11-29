defmodule Blitz.LocalLock do
  @moduledoc false
  use GenServer

  # The cache owner owns the lock service too. Workers execute the protected
  # operations themselves; this process only hands off tickets by key.
  def new_table(name) do
    table = :ets.new(name, [:set, :public])
    {:ok, server} = GenServer.start(__MODULE__, self())
    :ets.insert(table, {__MODULE__, server})
    table
  end

  def delete_table(table) do
    GenServer.stop(server(table))
  after
    :ets.delete(table)
  end

  def with_table(name, fun) do
    table = new_table(name)

    try do
      fun.(table)
    after
      delete_table(table)
    end
  end

  def with_lock(table, key, fun) do
    server = server(table)

    case GenServer.call(server, {:acquire, key}, :infinity) do
      {:ok, ticket} ->
        try do
          fun.()
        after
          :ok = GenServer.call(server, {:release, key, ticket}, :infinity)
        end

      :recursive ->
        raise ArgumentError, "recursive invocation-local lock"
    end
  end

  defp server(table), do: :ets.lookup_element(table, __MODULE__, 2)

  @impl true
  def init(owner) do
    {:ok, %{owner: Process.monitor(owner), queues: %{}, tickets: %{}}}
  end

  @impl true
  def handle_call({:acquire, key}, {pid, _} = from, state) do
    case Map.get(state.queues, key, []) do
      [{{^pid, _}, _ticket} | _waiting] -> {:reply, :recursive, state}
      entries -> enqueue(state, key, from, entries)
    end
  end

  def handle_call({:release, key, ticket}, {pid, _}, state) do
    [{{^pid, _}, ^ticket} | waiting] = Map.fetch!(state.queues, key)
    Process.demonitor(ticket, [:flush])
    state = %{state | tickets: Map.delete(state.tickets, ticket)}
    {:reply, :ok, handoff(state, key, waiting)}
  end

  defp enqueue(state, key, {pid, _tag} = from, entries) do
    ticket = Process.monitor(pid)
    state = put_in(state.tickets[ticket], key)
    state = put_in(state.queues[key], entries ++ [{from, ticket}])

    if entries == [], do: {:reply, {:ok, ticket}, state}, else: {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{owner: owner} = state)
      when ref == owner do
    {:stop, :normal, state}
  end

  def handle_info({:DOWN, ticket, :process, _pid, _reason}, state) do
    case Map.fetch(state.tickets, ticket) do
      {:ok, key} ->
        state = %{state | tickets: Map.delete(state.tickets, ticket)}
        {:noreply, remove_dead(state, key, ticket, Map.fetch!(state.queues, key))}

      :error ->
        {:noreply, state}
    end
  end

  defp remove_dead(state, key, ticket, [{_from, head} | waiting]) when head == ticket,
    do: handoff(state, key, waiting)

  defp remove_dead(state, key, ticket, entries) do
    put_in(state.queues[key], Enum.reject(entries, fn {_from, ref} -> ref == ticket end))
  end

  defp handoff(state, key, []), do: %{state | queues: Map.delete(state.queues, key)}

  defp handoff(state, key, [{from, ticket} | _waiting] = entries) do
    GenServer.reply(from, {:ok, ticket})
    put_in(state.queues[key], entries)
  end
end
