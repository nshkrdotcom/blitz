defmodule Blitz.TestState.Observation do
  @moduledoc false
  alias Blitz.LocalLock

  def invalidate(opts, roots \\ :all) do
    if table = opts[:observation_cache] do
      LocalLock.with_lock(table, {__MODULE__, :mutation_revisions}, fn ->
        :ets.insert(table, {:mutation_revisions, advance(revisions(table), roots)})
      end)
    end

    :ok
  end

  # Keep mutation state in one row, independent of the number of cached
  # facts. Publication is serialized, and readers see one complete revision.
  defp revisions(table), do: :ets.lookup_element(table, :mutation_revisions, 2, {nil, %{}})

  defp advance(_previous, :all), do: {make_ref(), %{}}

  defp advance({opaque, current}, roots) do
    revision = make_ref()
    {opaque, Enum.reduce(roots, current, &Map.put(&2, Path.expand(&1), revision))}
  end

  # A verification's unique reference admits only leaf reads made within
  # that verification. A plain true still forces every read. Composite
  # inventories must be rebuilt even when their leaves are current.
  def read(opts, identity, fun),
    do: read_fact(opts, identity, fn _ -> fun.() end, opts[:fresh_observation?])

  def read_composite(opts, identity, fun),
    do: read_fact(opts, identity, fun, opts[:fresh_observation?] not in [nil, false])

  defp read_fact(opts, identity, fun, freshness) do
    case opts[:observation_cache] do
      nil ->
        {fun.(opts), :read}

      table ->
        read_published(table, identity, opts, fun, freshness)
    end
  end

  defp read_published(table, identity, opts, fun, freshness) do
    key = {:input_fact, identity}

    case cached(table, key, identity, freshness) do
      {:ok, value} ->
        {value, :cached}

      :miss ->
        LocalLock.with_lock(table, {__MODULE__, key}, fn ->
          cached_or_refresh(table, key, identity, opts, fun, freshness)
        end)
    end
  end

  # Published facts need no ticket. Refreshes remove the previous publication
  # before reading, so a concurrent miss joins the same serialized refresh.
  defp cached(table, key, identity, freshness) do
    case :ets.lookup(table, key) do
      [{^key, before, scope, value}]
      when freshness in [nil, false] or (is_reference(freshness) and freshness == scope) ->
        if epochs(table, identity) == before, do: {:ok, value}, else: :miss

      _other ->
        :miss
    end
  end

  defp cached_or_refresh(table, key, identity, opts, fun, freshness) do
    case cached(table, key, identity, freshness) do
      {:ok, value} -> {value, :cached}
      :miss -> refresh(table, key, identity, opts, fun, freshness)
    end
  end

  defp refresh(table, key, identity, opts, fun, freshness) do
    :ets.delete(table, key)
    before = epochs(table, identity)
    value = fun.(opts)
    if epochs(table, identity) == before, do: :ets.insert(table, {key, before, freshness, value})
    {value, :read}
  end

  defp epochs(table, identity) do
    paths = fact_paths(identity)
    {opaque, revisions} = revisions(table)

    roots =
      Map.filter(revisions, fn {root, _revision} -> Enum.any?(paths, &overlap?(&1, root)) end)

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

  defp overlap?("/", _path), do: true
  defp overlap?(_path, "/"), do: true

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
