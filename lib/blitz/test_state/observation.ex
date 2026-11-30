defmodule Blitz.TestState.Observation do
  @moduledoc false
  alias Blitz.LocalLock

  def invalidate(opts, roots \\ :all) do
    if table = opts[:observation_cache], do: invalidate_roots(table, roots)
    :ok
  end

  defp invalidate_roots(table, :all),
    do: :ets.update_counter(table, :opaque_epoch, 1, {:opaque_epoch, 0})

  defp invalidate_roots(table, roots) do
    Enum.each(roots, fn root ->
      key = {:root_epoch, Path.expand(root)}
      :ets.update_counter(table, key, 1, {key, 0})
    end)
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
        if epochs(table, identity) == before, do: {:ok, value}, else: :miss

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
    before = epochs(table, identity)
    value = fun.(opts)
    if epochs(table, identity) == before, do: :ets.insert(table, {key, before, value})
    {value, :read}
  end

  defp epochs(table, identity) do
    paths = fact_paths(identity)
    opaque = :ets.update_counter(table, :opaque_epoch, 0, {:opaque_epoch, 0})

    roots =
      :ets.match_object(table, {{:root_epoch, :_}, :_})
      |> Enum.filter(fn {{:root_epoch, root}, _} -> Enum.any?(paths, &overlap?(&1, root)) end)
      |> Enum.sort()

    {opaque, roots}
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

  defp overlap?(a, b),
    do: a == b or String.starts_with?(a, b <> "/") or String.starts_with?(b, a <> "/")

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
