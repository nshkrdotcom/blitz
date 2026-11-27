# Impact CI

Impact CI decides which exact project/task states need execution. It is separate
from resource scheduling. Selected commands use the same scheduler as ordinary
workspace commands; skipped commands do not consume reservations.

```bash
mix blitz.workspace.impact test
mix blitz.workspace.impact compile --dry-run
mix blitz.workspace.impact docs --base main --head HEAD
mix blitz.workspace.impact test --force
mix blitz.workspace.impact test --dry-run -- --seed 0
```

The task state includes the selected project, task, command and args, working
directory, environment hash, command resource estimates, workspace configuration,
project and dependency fingerprints, Elixir/OTP and Blitz versions. The version
change to 0.5.0 invalidates old scheduler-version evidence naturally.

`Blitz.MixWorkspace.Impact.run_many!/3` reuses one workspace snapshot for a
multi-task pipeline and can use a successful clean-pipeline manifest to avoid
rebuilding unchanged fingerprints. The latest clean baseline can cover
unimpacted project/task pairs in dirty workspaces. Exact passed-state indexes
cover already-proven task states. The scheduler never treats a skipped or
blocked command as a newly passed result.

Decisions are `:run`, `:skip` or `:force_run`; `coverage_source` distinguishes
`:exact_task_state`, `:clean_baseline`, `:impacted`, `:force` and
`:missing_clean_baseline`. Dry-runs explain decisions without executing commands
or writing task state.

## Impact rules

- `mix.exs`: all known task families.
- `mix.lock`: compile, test, Dialyzer and docs; lockfile output churn does not
  alone select dependency acquisition.
- Markdown, docs and guides: docs.
- `.formatter.exs`: format; `.credo.exs`: Credo.
- Test files: format, test and Credo.
- Elixir source: format, compile, test, Credo, Dialyzer and docs.
- Unknown inputs: conservative task selection.

Dependency-sensitive tasks expand through reverse local dependency closure.
Workspace invalidator files and source-selection overlays participate in the
fingerprint and conservatively expand impact. Dependency acquisition uses
narrower declaration inputs. Unresolved Git dependencies must not receive
reusable deterministic evidence. Sibling repositories are fingerprinted from
their own worktrees.

A typical pipeline:

```elixir
Blitz.MixWorkspace.Impact.run_many!(workspace, [
  {:deps_get, []},
  {:format, ["--check-formatted"]},
  {:compile, []},
  {:test, []},
  {:credo, ["--strict"]},
  {:dialyzer, []},
  {:docs, []}
], opts)
```

Tasks pipeline by project id, not by workspace-wide barriers. The scheduler
accounts for all active task families under one CPU/memory budget. Workspace
and impact execution stop admitting new commands after the first failure,
allow active commands to finish, persist the results that actually ran, and
raise. No new successful clean-pipeline manifest is written for a failed run.

See [Test state](test_state.md) for persistence and [Resource scheduling](resource_scheduling.md)
for admission policy. Physical dependency/build artifacts are not implied by a
passed task-state record; bootstrap them separately when required.
