defmodule Mix.Tasks.Blitz.Workspace.Impact do
  use Mix.Task

  alias Blitz.MixWorkspace

  @moduledoc """
  Run a configured workspace task using current exact v2 evidence.
  Dry-run is provisional and never writes state. `--explain` shows decision
  reasons and enables runner trace unless diagnostics are explicitly set.

  Usage:

      mix blitz.workspace.impact test --dry-run
      mix blitz.workspace.impact compile --base main --head HEAD
      mix blitz.workspace.impact test --store-dir /tmp/blitz-test-state --retention audit
      mix blitz.workspace.impact --dry-run test -- --seed 0
      mix blitz.workspace.impact test --force --blitz-timeout 120000 -- --seed 0

  Before `--`, accept one task and only `--dry-run`, `--force`/`-f`,
  `--explain`, `--base`, `--head`, `--store-dir`, `--retention compact|audit`,
  and the shared `mix blitz.workspace` reserved runner switches. Unknown
  flags and extra positionals are errors. Child arguments must follow `--`.
  Explicit store directories resolve to a `v2` subdirectory.
  """

  @shortdoc "Run a Blitz workspace task with impact-aware skipping"

  @impl Mix.Task
  def run(args) do
    {task_name, task_args, opts, runner_opts} = Blitz.CLI.parse(args, :impact)
    workspace = MixWorkspace.load!()
    task = MixWorkspace.resolve_task_name!(workspace, task_name)

    MixWorkspace.Impact.run!(
      workspace,
      task,
      task_args,
      Keyword.put(opts, :runner_opts, runner_opts)
    )
  after
    Mix.Task.reenable("blitz.workspace.impact")
  end
end
