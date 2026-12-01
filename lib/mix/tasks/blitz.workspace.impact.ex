defmodule Mix.Tasks.Blitz.Workspace.Impact do
  use Mix.Task

  @moduledoc "Run a workspace task with impact-aware evidence: `mix blitz.workspace.impact TASK [--force|--dry-run|--explain] -- [child args]`."
  @shortdoc "Run a Blitz workspace task with automatic impact-aware reuse"

  alias Blitz.MixWorkspace.Impact, as: WorkspaceImpact

  @impl Mix.Task
  def run(args) do
    {name, child, impact, runner} = Blitz.CLI.parse(args, :impact)
    workspace = Blitz.MixWorkspace.load!()
    task = Blitz.MixWorkspace.resolve_task_name!(workspace, name)
    WorkspaceImpact.run!(workspace, task, child, Keyword.put(impact, :runner, runner))
  after
    Mix.Task.reenable("blitz.workspace.impact")
  end
end
