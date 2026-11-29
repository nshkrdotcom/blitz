defmodule Blitz.TestState.Observation do
  @moduledoc false

  # The table is owned by the invocation (or by a standalone observation).
  # A completion boundary is advanced before post-command verification. A
  # read that started before that boundary cannot certify the terminal result.
  def boundary(table), do: :ets.update_counter(table, :read_boundary, 1, {:read_boundary, 0})

  def invalidate(opts) do
    if table = opts[:observation_cache] do
      :ets.update_counter(table, :mutation_generation, 1, {:mutation_generation, 0})
    end

    :ok
  end

  def read(opts, identity, fun), do: read_composite(opts, identity, fn _opts -> fun.() end)

  # A composed observation is only as fresh as its oldest fact. The read's
  # starting boundary is propagated into every nested fact selection.
  def read_composite(opts, identity, fun) do
    case opts[:observation_cache] do
      nil -> {fun.(opts), :read}
      table -> locked_read(table, identity, opts, fun)
    end
  end

  def immutable(opts, identity, fun) do
    case opts[:memo] do
      nil ->
        fun.()

      table ->
        key = {:invocation_fact, identity}

        case :global.trans(
               {{__MODULE__, table, key}, self()},
               fn ->
                 case :ets.lookup(table, key) do
                   [{^key, value}] ->
                     value

                   [] ->
                     value = fun.()
                     :ets.insert(table, {key, value})
                     value
                 end
               end,
               [node()]
             ) do
          :aborted -> fun.()
          value -> value
        end
    end
  end

  defp locked_read(table, identity, opts, fun) do
    key = {:input_fact, identity}
    minimum = opts[:observation_minimum] || 0

    case :global.trans(
           {{__MODULE__, table, key}, self()},
           fn ->
             generation = counter(table, :mutation_generation)

             case :ets.lookup(table, key) do
               [{^key, ^generation, start, value}] when start >= minimum ->
                 {value, :cached}

               _other ->
                 start = max(minimum, counter(table, :read_boundary))
                 value = fun.(Keyword.put(opts, :observation_minimum, start))

                 if generation == counter(table, :mutation_generation) do
                   :ets.insert(table, {key, generation, start, value})
                 end

                 {value, :read}
             end
           end,
           [node()]
         ) do
      :aborted -> {fun.(opts), :read}
      result -> result
    end
  end

  defp counter(table, key), do: :ets.update_counter(table, key, 0, {key, 0})
end
