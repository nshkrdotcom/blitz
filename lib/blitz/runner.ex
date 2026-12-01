defmodule Blitz.Runner do
  @moduledoc false

  alias Blitz.{Command, Error, ProcessExecution, Result, Scheduler}

  @spec run([Blitz.stage()], [Blitz.option()]) ::
          {:ok, [[Result.t()]]} | {:error, Error.t(), [[Result.t()]]}
  def run(stages, opts), do: run(stages, opts, [])

  @doc false
  def run(stages, opts, internal) do
    options = validate_options!(opts)
    items = items!(stages)

    results =
      if items == [] do
        %{}
      else
        Scheduler.run_commands(items, options, internal)
      end

    by_stage = Enum.group_by(items, & &1.stage)

    grouped =
      Enum.map(Enum.with_index(stages), fn {_stage, stage_index} ->
        for item <- Map.get(by_stage, stage_index, []), result = results[item.index], do: result
      end)

    flat = List.flatten(grouped)

    if Enum.any?(flat, &Result.failed?/1),
      do: {:error, Error.new(flat), grouped},
      else: {:ok, grouped}
  end

  @doc false
  defdelegate validate_options!(opts), to: Scheduler

  @doc false
  def group_tools_available?, do: ProcessExecution.supported?()

  defp items!(stages) when is_list(stages) do
    {items, _previous} =
      stages
      |> Enum.with_index()
      |> Enum.flat_map(fn
        {%{commands: commands} = stage, number} when is_list(commands) ->
          unless Map.keys(stage) -- [:commands, :task] == [],
            do: raise(ArgumentError, "stage accepts only :commands and optional :task")

          commands = Enum.map(commands, &Command.new/1)
          ids = Enum.map(commands, & &1.id)
          if ids != Enum.uniq(ids), do: raise(ArgumentError, "duplicate id in stage #{number}")
          Enum.map(commands, &{number, &1})

        _ ->
          raise(ArgumentError, "expected stage with a commands list")
      end)
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {{stage, command}, index}, previous ->
        {%{
           stage: stage,
           index: index,
           command: command,
           predecessor: previous[command.id]
         }, Map.put(previous, command.id, index)}
      end)

    items
  end

  defp items!(_stages), do: raise(ArgumentError, "expected a list of stages")
end
