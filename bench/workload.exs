# Execute a trusted external fixture description, not project configuration
# from a child. Compile the tested checkout before using this driver.
[fixture] = System.argv()
{config, _} = Code.eval_file(fixture)
opts = Map.get(config, :opts, [])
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
      Blitz.MixWorkspace.run!(config.workspace, config.task, args)

    :workspace_plan ->
      config.workspace |> Blitz.MixWorkspace.plan(config.task, args) |> Blitz.run!(opts)

    :impact ->
      Blitz.MixWorkspace.Impact.run!(config.workspace, config.task, args, opts)
  end

elapsed = System.monotonic_time(:microsecond) - start
IO.puts("WORKLOAD_US=#{elapsed}")
IO.inspect(result, label: "WORKLOAD_RESULT", limit: :infinity, printable_limit: :infinity)
