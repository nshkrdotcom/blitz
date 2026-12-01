defmodule Blitz.MixWorkspace.Impact do
  @moduledoc "Exact current-pass reuse for explicitly declared workspace inputs."

  alias Blitz.{Command, MixWorkspace, Result, Runner}
  alias Blitz.TestState.{Inputs, Store}

  @type task_spec :: atom() | {atom(), [String.t()]} | {atom(), [String.t()], keyword()}
  @task_options [:force, :explain, :only_projects, :command_mapper, :semantic_key]

  @doc "Run a single task, returning actual results and explicit skips."
  def run!(config, task, args \\ [], opts \\ []) do
    config |> run_many!([{task, args}], opts) |> hd()
  end

  @doc "Run tasks through the ordinary scheduler, fencing writers between read-only pipelines."
  def run_many!(config, specs, opts \\ []) do
    opts = options!(opts)
    workspace = MixWorkspace.load!(config)
    store = Store.new(workspace.root, opts)
    context = Inputs.context(workspace, store)

    roots =
      context.projects ++
        Map.keys(workspace.dependencies) ++ Enum.flat_map(workspace.dependencies, &elem(&1, 1))

    if Enum.any?(roots, &under_store?(&1, workspace.root, store.root)),
      do: raise(ArgumentError, "evidence store cannot contain a project or dependency root")

    steps = steps(workspace, specs, opts)

    if opts[:dry_run] do
      dry_run(steps, context, store)
    else
      Store.with_owner(store, fn owned -> execute_steps(steps, context, owned, opts) end)
    end
  end

  defp under_store?(path, root, store) do
    resolved = MixWorkspace.canonical_path(Path.expand(path, root))
    resolved == store or String.starts_with?(resolved, store <> "/")
  end

  @doc "Advisory decisions at the currently observable state; never write evidence or launch commands."
  def plan(config, task, args \\ [], opts \\ []),
    do: run!(config, task, args, Keyword.put(opts, :dry_run, true))

  defp options!(opts) do
    opts = Keyword.validate!(opts, @task_options ++ [:dry_run, :store_dir, :runner])

    boolean_option!(opts, :dry_run)

    _ = Runner.options!(Keyword.get(opts, :runner, []))
    validate_task_options!(opts)
    opts
  end

  defp validate_task_options!(opts) do
    boolean_option!(opts, :force)
    boolean_option!(opts, :explain)

    mapper = opts[:command_mapper]
    key = opts[:semantic_key]

    unless is_nil(mapper) or is_function(mapper, 1),
      do: raise(ArgumentError, "command_mapper must be a unary function")

    unless is_nil(key) or (is_binary(key) and key != ""),
      do: raise(ArgumentError, "semantic_key must be a nonempty string")

    selected = opts[:only_projects]

    unless is_nil(selected) or (is_list(selected) and Enum.all?(selected, &is_binary/1)),
      do: raise(ArgumentError, "only_projects must contain project paths")

    opts
  end

  defp boolean_option!(opts, key) do
    unless is_boolean(Keyword.get(opts, key, false)),
      do: raise(ArgumentError, "#{key} must be boolean")
  end

  defp steps(workspace, specs, opts) do
    projects = MixWorkspace.project_paths(workspace)

    specs
    |> Enum.with_index()
    |> Enum.flat_map(fn {spec, index} ->
      {task, args, task_opts} = normalize_spec!(spec)

      task_opts =
        Keyword.merge(opts, validate_task_options!(Keyword.validate!(task_opts, @task_options)))

      selected = select_projects(projects, task_opts[:only_projects])
      stages = MixWorkspace.stages(workspace, task, args, selected)

      stages
      |> Enum.with_index()
      |> Enum.map(fn {stage, number} ->
        config = MixWorkspace.task_config(workspace, stage.task)
        main? = number == length(stages) - 1
        mapper = task_opts[:command_mapper]
        # An opaque mapper without a declared semantic key is an unknown writer.
        commands = Enum.map(stage.commands, &map_command(&1, mapper))

        read_only? =
          main? and config.read_only? and (is_nil(mapper) or not is_nil(task_opts[:semantic_key])) and
            not Enum.any?(commands, &obvious_writer?/1)

        %{
          index: index,
          requested_task: task,
          task: stage.task,
          config: config,
          commands: commands,
          read_only?: read_only?,
          opts: task_opts
        }
      end)
    end)
  end

  defp normalize_spec!(task) when is_atom(task), do: {task, [], []}
  defp normalize_spec!({task, args}) when is_atom(task) and is_list(args), do: {task, args, []}

  defp normalize_spec!({task, args, opts}) when is_atom(task) and is_list(args) and is_list(opts),
    do: {task, args, opts}

  defp normalize_spec!(spec),
    do: raise(ArgumentError, "invalid task specification: #{inspect(spec)}")

  defp select_projects(projects, nil), do: projects

  defp select_projects(projects, selected) do
    unknown = selected -- projects
    if unknown != [], do: raise(ArgumentError, "unknown projects: #{inspect(unknown)}")
    Enum.filter(projects, &(&1 in selected))
  end

  defp map_command(command, nil), do: command

  defp map_command(command, mapper) do
    mapped = Command.new(mapper.(command))

    unless mapped.id == command.id and mapped.cd == command.cd,
      do: raise(ArgumentError, "command_mapper must preserve project id and working directory")

    # Mapping may not silently drop declared prerequisites.
    %{mapped | requires: Enum.uniq(command.requires ++ mapped.requires)}
  end

  defp obvious_writer?(command) do
    if Path.basename(command.command) == "mix" do
      case command.args do
        ["format" | args] ->
          {opts, _, _} = OptionParser.parse(args, strict: [check_formatted: :boolean])
          not Keyword.get(opts, :check_formatted, false)

        [task | _] ->
          task in ["deps.get", "deps.update", "deps.clean", "deps.unlock", "clean"]

        [] ->
          true
      end
    else
      false
    end
  end

  defp execute_steps(steps, context, store, opts) do
    # Only consecutive declared read-only stages overlap across projects.
    # Acquisition and unknown writers are actual command stages, not synthetic
    # preparation/verification jobs, and fence all other work.
    steps
    |> Enum.chunk_by(& &1.read_only?)
    |> Enum.flat_map(fn
      [%{read_only?: true} | _] = batch -> [batch]
      writers -> Enum.map(writers, &[&1])
    end)
    |> Enum.flat_map(&execute_batch(&1, context, store, opts))
    |> summaries()
  end

  defp execute_batch(steps, context, store, opts) do
    if not hd(steps).read_only? and Enum.any?(steps, &(&1.commands != [])),
      do: Store.revoke_all!(store)

    by_stage = List.to_tuple(steps)
    stages = Enum.map(steps, &Map.take(&1, [:task, :commands]))

    policy = %{
      skip: fn stage, command -> check_skip(elem(by_stage, stage), command, context, store) end,
      run: fn stage, command, execute ->
        step = elem(by_stage, stage)

        if step.read_only?,
          do: validate_command(step, command, context, store, execute),
          else: execute.()
      end
    }

    runner = Keyword.put_new(Keyword.get(opts, :runner, []), :fail_fast?, true)

    {error, grouped} =
      case Runner.run(stages, runner, policy) do
        {:ok, grouped} -> {nil, grouped}
        {:error, error, grouped} -> {error, grouped}
      end

    # Admission errors and worker crashes before the wrapper could revoke also
    # invalidate that task's pass. Successful active workers already finalized.
    paired = Enum.zip(steps, grouped)

    Enum.each(paired, &revoke_failed(&1, store))

    if error, do: raise(error)
    Enum.map(paired, fn {step, outcomes} -> {step, outcomes} end)
  end

  defp revoke_failed({%{read_only?: true, task: task}, outcomes}, store) do
    for %Result{failure_kind: kind, id: id} <- outcomes, not is_nil(kind) do
      Store.revoke!(store, id, task)
    end
  end

  defp revoke_failed(_, _), do: :ok

  defp check_skip(step, command, context, store) do
    decision = decision(step, command, context, store)
    explain(step, command, decision)

    case decision do
      {:skip, reason} -> {:skip, command.id, reason}
      {:run, _} -> :run
    end
  end

  defp validate_command(step, command, context, store, execute) do
    # Reobserve at actual readiness, not at an earlier skip check or plan.
    # Invalidate first, so a crash in input observation cannot leave old proof.
    Store.revoke!(store, command.id, step.task)
    before = observe(step, command, context)
    result = execute.()

    if not Result.failed?(result) and match?({:ok, _}, before) and
         Inputs.outputs_present?(command, step.config) and
         observe(step, command, context) == before do
      {:ok, digest} = before
      Store.publish!(store, command.id, step.task, digest)
    end

    result
  end

  defp observe(%{read_only?: false}, _, _), do: {:unknown, :writer}
  defp observe(%{config: %{evidence: nil}}, _, _), do: {:unknown, :evidence_not_declared}

  defp observe(step, command, context),
    do: Inputs.snapshot(context, command, step.config, step.opts[:semantic_key])

  defp decision(step, command, context, store) do
    cond do
      not step.read_only? ->
        {:run, :writer}

      step.opts[:force] ->
        {:run, :forced}

      is_nil(step.config.evidence) ->
        {:run, :evidence_not_declared}

      not Inputs.outputs_present?(command, step.config) ->
        {:run, :missing_required_outputs}

      true ->
        current_pass_decision(step, command, context, store)
    end
  end

  # A cold miss needs no pre-admission input observation.
  defp current_pass_decision(step, command, context, store) do
    case Store.current_pass(store, command.id, step.task) do
      nil -> {:run, :no_current_pass}
      digest -> compare_pass(observe(step, command, context), digest)
    end
  end

  defp compare_pass({:ok, digest}, digest), do: {:skip, :current_pass}
  defp compare_pass({:ok, _}, _), do: {:run, :inputs_changed}
  defp compare_pass({:unknown, reason}, _), do: {:run, reason}

  defp dry_run(steps, context, store) do
    {pairs, _} =
      Enum.map_reduce(steps, false, fn step, mutated? ->
        outcomes = Enum.map(step.commands, &plan_command(step, &1, context, store, mutated?))
        {{step, outcomes}, mutated? or (not step.read_only? and step.commands != [])}
      end)

    summaries(pairs)
  end

  defp plan_command(step, command, context, store, mutated?) do
    decision =
      if mutated?, do: {:run, :preceding_writer}, else: decision(step, command, context, store)

    explain(step, command, decision, true)
    {action, reason} = decision
    {:planned, command.id, action, reason}
  end

  defp explain(step, command, decision, always? \\ false) do
    if always? or step.opts[:explain] do
      {action, reason} = decision
      IO.puts("#{step.task} #{command.id}: #{action} (#{inspect(reason)})")
    end
  end

  defp summaries(pairs) do
    pairs
    |> Enum.chunk_by(fn {step, _} -> step.index end)
    |> Enum.map(fn entries ->
      {first, _} = hd(entries)

      stages =
        Enum.map(entries, fn {step, outcomes} -> %{task: step.task, outcomes: outcomes} end)

      all = Enum.flat_map(stages, & &1.outcomes)

      %{
        task: first.requested_task,
        stages: stages,
        executed_results: for(%Result{} = result <- all, do: result),
        skipped: for({:skip, id, reason} <- all, do: {id, reason}),
        planned: for({:planned, id, action, reason} <- all, do: {id, action, reason})
      }
    end)
  end
end
