defmodule Mix.Tasks.Blitz.Workspace.Impact do
  use Mix.Task

  @moduledoc "Run a workspace task with declared-input evidence: `mix blitz.workspace.impact TASK [--force|--dry-run|--explain] -- [child args]`."
  @shortdoc "Run a Blitz workspace task with exact current-pass reuse"

  @impl Mix.Task
  def run(args) do
    {name, child, impact, runner} = Blitz.CLI.parse(args, :impact)
    workspace = Blitz.MixWorkspace.load!()
    task = Blitz.MixWorkspace.resolve_task_name!(workspace, name)
    Blitz.MixWorkspace.Impact.run!(workspace, task, child, Keyword.put(impact, :runner, runner))
  after
    Mix.Task.reenable("blitz.workspace.impact")
  end
end
