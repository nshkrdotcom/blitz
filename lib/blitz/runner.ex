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
        scheduler = Scheduler.start(self(), options, internal)

        try do
          feed(scheduler, items, %{}, %{}, %{}, false, options[:fail_fast?])
        after
          Scheduler.close(scheduler)
        end
      end

    grouped =
      Enum.map(Enum.with_index(stages), fn {_stage, stage_index} ->
        for item <- items, item.stage == stage_index, result = results[item.index], do: result
      end)

    flat = List.flatten(grouped)

    if Enum.any?(flat, &Result.failed?/1),
      do: {:error, Error.new(flat), grouped},
      else: {:ok, grouped}
  end

  defp feed(scheduler, pending, running, results, blocked, failed?, fail_fast?) do
    pending =
      Enum.reject(pending, &(Map.has_key?(blocked, &1.command.id) or (failed? and fail_fast?)))

    {ready, pending} =
      Enum.split_with(pending, &(is_nil(&1.predecessor) or Map.has_key?(results, &1.predecessor)))

    if ready != [],
      do:
        :ok =
          Scheduler.submit_many(
            scheduler,
            Enum.map(ready, &{&1.index, %{command: &1.command, stage: &1.stage}})
          )

    running = Map.merge(running, Map.new(ready, &{&1.index, &1}))

    if map_size(running) == 0 do
      results
    else
      receive do
        {:started, pid, _ref} when pid == scheduler.pid ->
          feed(scheduler, pending, running, results, blocked, failed?, fail_fast?)

        {:completed, pid, ref, outcome} when pid == scheduler.pid ->
          {item, running} = Map.pop!(running, ref)

          {results, blocked, failed?} =
            settle(outcome, item, running, {results, blocked, failed?}, scheduler, fail_fast?)

          Scheduler.acknowledge(scheduler, ref)
          feed(scheduler, pending, running, results, blocked, failed?, fail_fast?)

        {:DOWN, monitor, :process, pid, reason} = message
        when monitor == scheduler.monitor and pid == scheduler.pid ->
          send(self(), message)
          exit({:scheduler_crash, reason})
      end
    end
  end

  defp settle(
         {:ok, %Result{} = result},
         item,
         running,
         {results, blocked, failed?},
         scheduler,
         fail_fast?
       ) do
    results = Map.put(results, item.index, result)

    if Result.failed?(result) do
      if fail_fast?, do: Enum.each(Map.keys(running), &Scheduler.cancel_queued(scheduler, &1))
      {results, Map.put(blocked, item.command.id, true), true}
    else
      {results, blocked, failed?}
    end
  end

  defp settle(:canceled, item, _running, {results, blocked, failed?}, _scheduler, _fail_fast?),
    do: {results, Map.put(blocked, item.command.id, true), failed?}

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
          Enum.map(commands, &{number, Map.get(stage, :task), &1})

        _ ->
          raise(ArgumentError, "expected stage with a commands list")
      end)
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {{stage, task, command}, index}, previous ->
        {%{
           stage: stage,
           task: task,
           index: index,
           command: command,
           predecessor: previous[command.id]
         }, Map.put(previous, command.id, index)}
      end)

    items
  end

  defp items!(_stages), do: raise(ArgumentError, "expected a list of stages")
end
