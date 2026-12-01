defmodule Blitz.Bench.Workload do
  @moduledoc false

  def run_file!(fixture) do
    {config, _} = Code.eval_file(fixture)
    run!(config)
  end

  def run!(config) do
    opts = Map.get(config, :opts, [])

    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "benchmark fixture :opts must be a keyword list")

    args = Map.get(config, :args, [])
    start = System.monotonic_time(:microsecond)

    result =
      case Map.fetch!(config, :mode) do
        :raw ->
          stages =
            Enum.map(Map.fetch!(config, :stages), fn stage ->
              %{stage | commands: Enum.map(stage.commands, &Blitz.command/1)}
            end)

          Blitz.run!(stages, opts)

        :workspace ->
          if opts != [],
            do: raise(ArgumentError, ":workspace measures default execution; use :workspace_plan for runner options")

          Blitz.MixWorkspace.run!(config.workspace, config.task, args)

        :workspace_plan ->
          config.workspace
          |> Blitz.MixWorkspace.plan(config.task, args)
          |> Blitz.run!(Keyword.put_new(opts, :fail_fast?, true))

        :impact ->
          Blitz.MixWorkspace.Impact.run!(config.workspace, config.task, args, opts)
      end

    elapsed = System.monotonic_time(:microsecond) - start
    IO.puts("WORKLOAD_US=#{elapsed}")
    IO.inspect(result, label: "WORKLOAD_RESULT", limit: :infinity, printable_limit: :infinity)
  end
end
