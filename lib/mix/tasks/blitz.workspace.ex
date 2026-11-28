defmodule Mix.Tasks.Blitz.Workspace do
  use Mix.Task

  @moduledoc """
  Run a configured Blitz workspace task from the current Mix project.

  Usage:

      mix blitz.workspace <task> [child args] [--blitz-* options] [-- child args]

  Reserved options before `--`: `--blitz-cpu N`, `--blitz-memory-mib N`,
  `--blitz-timeout MS|infinity`, `--blitz-memory-wait-timeout MS`,
  `--blitz-diagnostics off|summary|trace`, and the boolean switches
  `--[no-]blitz-fail-fast`, `--[no-]blitz-announce`,
  `--[no-]blitz-emit-output`, `--[no-]blitz-prefix-output`,
  `--[no-]blitz-elastic-cpu`. Elastic CPU is experimental and off by default.
  Other child tokens retain their exact order. The suffix after the first
  literal `--` is forwarded verbatim. Last repeated reserved option wins.
  """

  @shortdoc "Run a configured Blitz workspace task"

  @impl Mix.Task
  def run(args) do
    {task_name, child_args, [], runner_opts} = Blitz.CLI.parse(args, :workspace)
    workspace = Blitz.MixWorkspace.load!()
    task = Blitz.MixWorkspace.resolve_task_name!(workspace, task_name)
    Blitz.MixWorkspace.run!(workspace, task, child_args, runner_opts)
  after
    Mix.Task.reenable("blitz.workspace")
  end
end
