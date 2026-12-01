defmodule Mix.Tasks.Blitz.Workspace do
  use Mix.Task

  @moduledoc "Run a configured workspace task: `mix blitz.workspace TASK [Blitz options] -- [child args]`."
  @shortdoc "Run a configured Blitz workspace task"

  @impl Mix.Task
  def run(args) do
    {name, child, _, runner} = Blitz.CLI.parse(args, :workspace)
    workspace = Blitz.MixWorkspace.load!()
    task = Blitz.MixWorkspace.resolve_task_name!(workspace, name)
    Blitz.MixWorkspace.run!(workspace, task, child, runner)
  after
    Mix.Task.reenable("blitz.workspace")
  end
end
