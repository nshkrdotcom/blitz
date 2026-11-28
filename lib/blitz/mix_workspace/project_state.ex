defmodule Blitz.MixWorkspace.ProjectState do
  @moduledoc false

  alias Blitz.{Command, MixWorkspace}
  alias Blitz.MixWorkspace.DependencyState
  alias Blitz.TestState.Hash

  @spec snapshot_all(map(), keyword()) :: map()
  def snapshot_all(workspace, opts \\ []) do
    workspace = MixWorkspace.load!(workspace)
    commands = Keyword.get_lazy(opts, :commands, fn -> default_commands(workspace) end)
    DependencyState.snapshot_all(workspace, Map.new(commands), opts)
  end

  @spec snapshot(map(), Command.t(), keyword()) :: map()
  def snapshot(workspace, command, opts \\ []),
    do: DependencyState.snapshot(MixWorkspace.load!(workspace), command, opts)

  @spec task_hash(map(), atom() | String.t()) :: String.t() | nil
  def task_hash(state, task) do
    task = task_name(task)
    selected = task_inputs(state, task)

    if Map.get(state, :status) == :ok and
         Enum.all?(selected, fn {_key, value} -> not is_nil(value) end) do
      Hash.hash("project-task:" <> task, %{
        schema: Hash.schema(),
        library: Hash.library_version(),
        project_path: state.project_path,
        root: state.root,
        context: state.effective_context,
        toolchain: state.toolchain,
        mix: state.mix_exs_hash,
        config: state.config_hash,
        workspace_invalidators: state.workspace_invalidators_hash,
        semantic_config: task_configuration(state, task),
        inputs: selected
      })
    end
  end

  @spec local_dependency_graph(map()) :: map()
  def local_dependency_graph(states) do
    Map.new(states, fn {project, state} ->
      {project,
       Map.get(state, :transitive_local_dependencies, Map.get(state, :local_dependencies, []))}
    end)
  end

  defp task_inputs(state, "deps.get") do
    Map.take(state, [:mix_lock_hash, :dependency_declaration_hash, :acquisition_scope])
  end

  defp task_inputs(state, "format") do
    Map.take(state, [:format_hash, :other_hash, :mix_lock_hash, :dependency_hash])
  end

  defp task_inputs(state, task) when task in ["compile", "dialyzer"] do
    Map.take(state, [:source_hash, :other_hash, :mix_lock_hash, :dependency_hash])
  end

  defp task_inputs(state, "test") do
    Map.take(state, [:source_hash, :test_hash, :other_hash, :mix_lock_hash, :dependency_hash])
  end

  defp task_inputs(state, "credo") do
    Map.take(state, [
      :source_hash,
      :test_hash,
      :credo_hash,
      :other_hash,
      :mix_lock_hash,
      :dependency_hash
    ])
  end

  defp task_inputs(state, "docs") do
    Map.take(state, [:source_hash, :docs_hash, :other_hash, :mix_lock_hash, :dependency_hash])
  end

  defp task_inputs(state, _task),
    do: Map.take(state, [:files_hash, :mix_lock_hash, :dependency_hash])

  defp task_configuration(%{inspection: inspection}, task) when is_map(inspection) do
    configuration = inspection["semantic_config"]

    key =
      case task do
        "test" -> "test_coverage"
        "docs" -> "docs"
        "dialyzer" -> "dialyzer"
        _other -> nil
      end

    %{common: configuration["common"], task: if(key, do: configuration[key], else: nil)}
  end

  defp task_configuration(_state, _task), do: nil
  defp task_name(:deps_get), do: "deps.get"
  defp task_name(task) when is_atom(task), do: Atom.to_string(task)
  defp task_name(task) when is_binary(task), do: task

  defp default_commands(workspace) do
    task =
      if Map.has_key?(workspace.tasks, :test),
        do: :test,
        else: workspace.tasks |> Map.keys() |> Enum.sort() |> hd()

    Map.new(
      MixWorkspace.project_paths(workspace),
      &{&1, MixWorkspace.command(workspace, &1, task, [])}
    )
  end
end
