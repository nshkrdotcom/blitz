defmodule Blitz.TestState.Observation do
  @moduledoc false
  alias Blitz.LocalLock

  def invalidate(opts, roots \\ :all) do
    if table = opts[:observation_cache], do: invalidate_roots(table, roots)
    :ok
  end

  defp invalidate_roots(table, :all), do: publish_epochs(table, [:opaque_epoch])
  defp invalidate_roots(_table, []), do: :ok

  defp invalidate_roots(table, roots) do
    keys = Enum.flat_map(roots, &scope_keys(&1, :root_epoch, :subtree_epoch))
    publish_epochs(table, keys)
  end

  # One atomic write publishes the mutation and every affected index entry.
  # Unique tokens cannot revert to an earlier generation, even when mutations
  # from different workers overlap or finish in a different order.
  defp publish_epochs(table, keys) do
    token = make_ref()
    :ets.insert(table, Enum.map(Enum.uniq([:mutation_epoch | keys]), &{&1, token}))
  end

  def read(opts, identity, fun), do: read_composite(opts, identity, fn _ -> fun.() end)

  def read_composite(opts, identity, fun) do
    case opts[:observation_cache] do
      nil ->
        {fun.(opts), :read}

      table ->
        read_published(table, {:input_fact, identity}, identity, opts, fun)
    end
  end

  defp read_published(table, key, identity, opts, fun) do
    case cached(table, key, identity, opts) do
      {:ok, value} ->
        {value, :cached}

      :miss ->
        LocalLock.with_lock(table, {__MODULE__, key}, fn ->
          cached_or_refresh(table, key, identity, opts, fun)
        end)
    end
  end

  # Published facts need no ticket. Refreshes remove the previous publication
  # before reading, so a concurrent miss joins the same serialized refresh.
  defp cached(table, key, identity, opts) do
    case {:ets.lookup(table, key), opts[:fresh_observation?]} do
      {[{^key, before, value}], fresh?} when fresh? in [nil, false] ->
        if current?(table, identity, before), do: {:ok, value}, else: :miss

      _other ->
        :miss
    end
  end

  defp cached_or_refresh(table, key, identity, opts, fun) do
    case cached(table, key, identity, opts) do
      {:ok, value} -> {value, :cached}
      :miss -> refresh(table, key, identity, opts, fun)
    end
  end

  defp refresh(table, key, identity, opts, fun) do
    :ets.delete(table, key)
    before = stamp(table, identity)
    value = fun.(opts)
    if current?(table, identity, before), do: :ets.insert(table, {key, before, value})
    {value, :read}
  end

  defp stamp(table, identity) do
    generation = epoch(table, :mutation_epoch)
    {generation, if(generation, do: scoped_epochs(table, identity), else: [])}
  end

  defp current?(table, identity, {generation, scope}) do
    generation == epoch(table, :mutation_epoch) or scope == scoped_epochs(table, identity)
  end

  # A mutation at an ancestor affects a path; a mutation at a descendant
  # affects its containing tree. The two indexes answer both with point
  # lookups, independent of how many unrelated roots have been mutated.
  defp scoped_epochs(table, identity) do
    keys =
      identity
      |> fact_paths()
      |> Enum.flat_map(&scope_keys(&1, :subtree_epoch, :root_epoch))

    for key <- Enum.uniq([:opaque_epoch | keys]), token = epoch(table, key), do: {key, token}
  end

  defp epoch(table, key), do: :ets.lookup_element(table, key, 2, nil)

  defp scope_keys(path, own, ancestor) do
    path = Path.expand(path)
    [{own, path} | Enum.map(ancestors(path), &{ancestor, &1})]
  end

  defp ancestors(path) do
    case Path.dirname(path) do
      ^path -> [path]
      parent -> [path | ancestors(parent)]
    end
  end

  defp fact_paths({:file_content, path, _signature}), do: [path]
  defp fact_paths({:explicit_inputs, _root, paths, _selection}), do: paths

  defp fact_paths({:project, root, selection}) do
    paths =
      selection
      |> Keyword.drop([:declared_roots, :excluded_paths, :store_dir, :git_options])
      |> absolute_paths()

    [root | paths]
  end

  defp fact_paths(identity), do: absolute_paths(identity)

  defp absolute_paths(value) when is_binary(value),
    do: if(Path.type(value) == :absolute, do: [value], else: [])

  defp absolute_paths(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> absolute_paths()

  defp absolute_paths(value) when is_list(value), do: Enum.flat_map(value, &absolute_paths/1)
  defp absolute_paths(value) when is_map(value), do: value |> Map.to_list() |> absolute_paths()
  defp absolute_paths(_), do: []

  def immutable(opts, identity, fun) do
    case opts[:memo] do
      nil ->
        fun.()

      table ->
        immutable_published(table, {:invocation_fact, identity}, fun)
    end
  end

  defp immutable_published(table, key, fun) do
    case :ets.lookup(table, key) do
      [{^key, value}] ->
        value

      [] ->
        LocalLock.with_lock(table, {__MODULE__, key}, fn ->
          immutable_value(table, key, fun)
        end)
    end
  end

  defp immutable_value(table, key, fun) do
    case :ets.lookup(table, key) do
      [{^key, value}] ->
        value

      [] ->
        value = fun.()
        :ets.insert(table, {key, value})
        value
    end
  end
end
