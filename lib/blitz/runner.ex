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
          execute(scheduler, items, options[:fail_fast?])
        after
          Scheduler.close(scheduler)
        end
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

  # Each ID is a chain. Only its first command, then the immediate successful
  # successor, enters the shared admission queue. No scan of blocked suffixes.
  defp execute(scheduler, items, fail_fast?) do
    {ready, waiting} = Enum.split_with(items, &is_nil(&1.predecessor))

    state = %{
      scheduler: scheduler,
      successors: Map.new(waiting, &{&1.predecessor, &1}),
      outstanding: 0,
      results: %{},
      fail_fast?: fail_fast?,
      stopped?: false
    }

    state |> submit_ready(ready) |> collect()
  end

  defp submit_ready(state, []), do: state

  defp submit_ready(state, items) do
    specs = Enum.map(items, &{&1.index, %{command: &1.command, stage: &1.stage}})
    :ok = Scheduler.submit_many(state.scheduler, specs)
    %{state | outstanding: state.outstanding + length(items)}
  end

  defp collect(%{outstanding: 0} = state), do: state.results

  defp collect(state) do
    receive do
      {:completed, pid, ref, outcome} when pid == state.scheduler.pid ->
        state = %{state | outstanding: state.outstanding - 1}
        state = settle(state, ref, outcome)
        # Queue newly ready work before releasing admission. A ready high
        # priority successor must compete with work already in the queue.
        Scheduler.acknowledge(state.scheduler, ref)
        collect(state)

      {:DOWN, monitor, :process, pid, reason} = message
      when monitor == state.scheduler.monitor and pid == state.scheduler.pid ->
        send(self(), message)
        exit({:scheduler_crash, reason})
    end
  end

  defp settle(state, ref, {:ok, %Result{} = result}) do
    {next, successors} = Map.pop(state.successors, ref)
    state = %{state | results: Map.put(state.results, ref, result), successors: successors}

    cond do
      state.stopped? -> state
      Result.failed?(result) -> stop_if_requested(state)
      is_nil(next) -> state
      true -> submit_ready(state, [next])
    end
  end

  defp settle(state, _ref, :canceled), do: state

  defp stop_if_requested(%{fail_fast?: true} = state) do
    :ok = Scheduler.fail_fast(state.scheduler)
    %{state | stopped?: true, successors: %{}}
  end

  defp stop_if_requested(state), do: state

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
