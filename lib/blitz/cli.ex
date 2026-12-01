defmodule Blitz.CLI do
  @moduledoc false

  # This explicit table reserves only Blitz's own prefix. Child argv never
  # passes through OptionParser's positional/invalid buckets.
  @values %{
    "--blitz-cpu" => {:budget, :cpu, :cpu},
    "--blitz-timeout" => {:runner, :timeout, :timeout},
    "--blitz-memory-mib" => {:budget, :memory_mib, :positive},
    "--blitz-memory-wait-timeout" => {:runner, :memory_wait_timeout, :nonnegative}
  }
  @booleans %{
    "--blitz-fail-fast" => {:fail_fast?, true},
    "--no-blitz-fail-fast" => {:fail_fast?, false},
    "--blitz-announce" => {:announce?, true},
    "--no-blitz-announce" => {:announce?, false},
    "--blitz-emit-output" => {:emit_output?, true},
    "--no-blitz-emit-output" => {:emit_output?, false},
    "--blitz-prefix-output" => {:prefix_output?, true},
    "--no-blitz-prefix-output" => {:prefix_output?, false}
  }
  @impact_values %{
    "--store-dir" => {:impact, :store_dir, :string},
    "--base" => {:impact, :base, :string},
    "--head" => {:impact, :head, :string},
    "--retention" => {:impact, :retention, :retention},
    "--keep-per-task" => {:impact, :keep_per_task, :history},
    "--keep-manifests" => {:impact, :keep_manifests, :history}
  }
  @impact_booleans %{
    "--dry-run" => {:dry_run, true},
    "--force" => {:force, true},
    "-f" => {:force, true},
    "--explain" => {:explain, true},
    "--no-dry-run" => {:dry_run, false},
    "--no-force" => {:force, false},
    "--no-explain" => {:explain, false}
  }

  @spec parse([String.t()], :workspace | :impact) ::
          {String.t(), [String.t()], keyword(), keyword()}
  def parse(args, mode) when mode in [:workspace, :impact] do
    {prefix, suffix} = split_separator(args, [])
    state = scan(prefix, mode, %{tokens: [], runner: [], budget: [], impact: []})
    tokens = Enum.reverse(state.tokens)

    {task, child} =
      case {mode, tokens} do
        {_, [task | rest]} when task != "" ->
          if String.starts_with?(task, "-") do
            Mix.raise("Expected a configured Blitz workspace task name")
          end

          {task, rest ++ suffix}

        _ ->
          Mix.raise("Expected a Blitz workspace task name")
      end

    runner =
      if state.budget == [],
        do: state.runner,
        else: Keyword.put(state.runner, :budget, Enum.sort(state.budget))

    {task, child, state.impact, runner}
  end

  defp split_separator([], acc), do: {Enum.reverse(acc), []}
  defp split_separator(["--" | rest], acc), do: {Enum.reverse(acc), rest}
  defp split_separator([arg | rest], acc), do: split_separator(rest, [arg | acc])

  defp scan([], _mode, state), do: state

  defp scan([token | rest], mode, state) do
    {flag, inline} = split_value(token)
    values = if mode == :impact, do: Map.merge(@values, @impact_values), else: @values

    cond do
      definition = values[flag] ->
        {value, rest} = take_value!(flag, inline, rest)
        {destination, key, type} = definition
        parsed = value!(flag, value, type)
        scan(rest, mode, Map.update!(state, destination, &Keyword.put(&1, key, parsed)))

      definition = @booleans[flag] ->
        boolean!(inline, flag)
        {key, value} = definition
        scan(rest, mode, %{state | runner: Keyword.put(state.runner, key, value)})

      definition = impact_boolean(mode, flag) ->
        {key, default} = definition
        value = impact_boolean_value!(inline, flag, default)
        scan(rest, mode, %{state | impact: Keyword.put(state.impact, key, value)})

      String.starts_with?(flag, ["--blitz-", "--no-blitz-"]) ->
        Mix.raise("Unknown reserved Blitz option #{flag}")

      unknown_impact_option?(mode, token) ->
        Mix.raise("Unknown impact option #{token}; child arguments must follow --")

      true ->
        scan(rest, mode, %{state | tokens: [token | state.tokens]})
    end
  end

  defp impact_boolean(:impact, flag), do: @impact_booleans[flag]
  defp impact_boolean(:workspace, _flag), do: nil

  defp unknown_impact_option?(:impact, token), do: String.starts_with?(token, "-")
  defp unknown_impact_option?(:workspace, _token), do: false

  defp split_value(token) do
    case String.split(token, "=", parts: 2) do
      [flag, value] -> {flag, value}
      [flag] -> {flag, nil}
    end
  end

  defp take_value!(flag, nil, [value | rest]) do
    if value == "" or String.starts_with?(value, "-"),
      do: Mix.raise("Missing value for #{flag}")

    {value, rest}
  end

  defp take_value!(flag, nil, []), do: Mix.raise("Missing value for #{flag}")
  defp take_value!(flag, "", _rest), do: Mix.raise("Missing value for #{flag}")
  defp take_value!(_flag, value, rest), do: {value, rest}

  defp boolean!(nil, _flag), do: :ok
  defp boolean!(_value, flag), do: Mix.raise("#{flag} does not accept a value")

  defp impact_boolean_value!(nil, _flag, default), do: default
  defp impact_boolean_value!("true", _flag, true), do: true
  defp impact_boolean_value!("false", _flag, true), do: false

  defp impact_boolean_value!(_value, flag, _default),
    do: Mix.raise("Invalid boolean value for #{flag}")

  defp value!(_flag, value, :string), do: value
  defp value!(_flag, "infinity", :history), do: :infinity
  defp value!(flag, value, :history), do: value!(flag, value, :nonnegative)
  defp value!(_flag, "infinity", :timeout), do: :infinity
  defp value!(flag, value, :timeout), do: value!(flag, value, :positive)
  defp value!(_flag, value, :retention) when value in ["compact", "audit"], do: value

  defp value!(flag, value, :cpu) do
    case Float.parse(value) do
      {cpu, ""} when cpu >= 0.001 -> cpu
      _ -> Mix.raise("Invalid value #{inspect(value)} for #{flag}")
    end
  end

  defp value!(flag, value, type) when type in [:positive, :nonnegative] do
    minimum = if type == :positive, do: 1, else: 0

    case Integer.parse(value) do
      {integer, ""} when integer >= minimum -> integer
      _ -> Mix.raise("Invalid value #{inspect(value)} for #{flag}")
    end
  end

  defp value!(flag, value, _type), do: Mix.raise("Invalid value #{inspect(value)} for #{flag}")
end
