# Impact CI

A successful Impact run can record a pass for each project. On a later run,
Blitz can skip the command when the pass matches its current inputs and the
required paths still exist. For example, editing a shared path dependency can
select its consumers for compilation while leaving an independent project
covered.

```sh
mix blitz.workspace.impact test
mix blitz.workspace.impact compile --dry-run
mix blitz.workspace.impact docs --base main --head HEAD
mix blitz.workspace.impact test --force
mix blitz.workspace.impact test --blitz-cpu 1.5 -- --seed 0
```

A dry run prints a decision and reason for each planned command. It does not
write evidence or run the planned tasks. Discovery can evaluate trusted
`mix.exs` code in a child process, so a dry run can have project-code side
effects. Use `--explain` for decisions during normal scheduling, or inspect
the stages and their decisions with `Blitz.MixWorkspace.Impact.plan/4`.

## What changes a decision?

Impact chooses the input profile from the actual command. For example, a
workspace task named `:lint` that runs `mix credo` gets the Credo profile.
The project definition and relevant configuration participate in each state.
Each task adds the inputs below.

| Mix task | Inputs and materialization |
| --- | --- |
| `compile`, `dialyzer` | Source, configuration, lock state, transitive path dependencies and materialized package contents |
| `test` | Compile inputs and tests |
| `docs` | Compile inputs, Markdown, `docs/`, `guides/` and discovered documentation extras |
| `format --check-formatted`, `credo` | Relevant source, tests, tooling configuration and dependencies. Literal formatter globs and data-only Credo selectors extend the profile. |
| `deps.get` | Dependency declarations and configuration across path dependencies. Blitz checks that selected packages are present. Lockfile changes alone normally do not invalidate a pass. |

Blitz reads conventional compiler, test and configuration trees even when Git
ignores files there. Configured compiler paths, test paths and configuration
paths extend those profiles. Path dependencies can live outside the workspace.
For formatter plugins, imported formatter configuration and configured Credo
checks, dependency source can also matter. Unresolved dynamic selectors,
alternate tooling config flags and formatter subdirectories prevent reuse.
Declare additional inputs for external checks, config imports or plugins.

**Nested Mix fixtures.** A nested `mix.exs` does not exclude files under the
parent's conventional input trees (`lib/`, `src/`, `include/`, `priv/`,
`config/` and `test/`). Separate nested projects outside those trees remain
excluded from the parent's scan unless their inputs are otherwise observed.
The parent's generated roots (`_build/`, `deps/` and `doc/`), repository
metadata and state storage remain excluded from the automatic file scan.
Directories with those output names inside input trees are not necessarily
outputs of the parent task. Changes there can invalidate a pass. Declare
additional inputs for files outside the observed scope.

Git helps explain the selection. A diff with both `--base` and `--head`
compares those revisions. With only `--base`, Blitz also includes edits since
HEAD and untracked files that Git reports. The API also accepts
workspace-relative `changed_files`. These paths can explain why an uncovered
project or reverse dependent needs a run. Skipping still requires an exact
pass. A tracked nested workspace can use a clean commit as a hint. A workspace
hidden by an enclosing repository's ignore rules cannot use that repository's
clean state.

The `impact_policy` option accepts additional `workspace_invalidators`,
`aggregate_docs_projects` for projects that collect workspace documentation,
and `deps_get_lockfile_self_invalidation: true` for lock-sensitive acquisition.
The default workspace invalidators include the root `mix.exs`,
`.mix_workspace_ops/sources.tsv`, `build_support/dependency_resolver.exs` and
`build_support/workspace_contract.exs`.

## Dependency discovery and preflight

Blitz reads conventional literal project definitions, including
supported data-only helpers and attributes. For a dynamic definition, Impact
starts a fresh Elixir process in the project directory with the command's
requested environment and arguments. It obtains the active declarations,
lockfile and deps path from that project. List umbrella children as workspace
projects to obtain reusable evidence. Alternate project files selected with
`MIX_EXS`, or CLI environment and target choices that Blitz cannot establish,
leave discovery unknown. Workspace tasks normally set `MIX_ENV` explicitly.
Their environment callback can also set `MIX_TARGET`.

Initial planning shares one inspection deadline across the selected projects
and tasks, including a dry run or the initial check of a clean manifest. Each
readiness observation gets a fresh budget for its dependency closure. The
inspection limit is 15 seconds or the shorter finite runner `timeout`.
The parent limits inspector output to 1 MiB and the JSON response to 8 MiB.
A failed or expired inspection leaves the dependency state unknown. Blitz
closes the port and a watchdog in the child halts ordinary BEAM code. This
deadline does not bound filesystem I/O, the entire pipeline, arbitrary native
code or detached children.

Preflight schedules acquisition when it finds evidence of missing dependencies.
For example, a readable lockfile and a missing deps directory can justify
bootstrapping the project. For locked packages, Blitz follows reachable Hex
children and checks pinned Git checkouts and their literal transitive Mix
dependencies. A missing checkout or wrong revision can trigger acquisition.
Tracked changes in a pinned checkout or unsupported Git options can leave
materialization unknown. These checks do not authenticate package contents.

The default acquisition command is `mix deps.get`. Configure a `:deps_get`
task to change it. Explicit `mix deps.get` uses `--only` and `--target` when
given and otherwise considers all environments and targets. The ordinary
workspace preflight can use fixed lock and deps paths even when a dependency
helper is dynamic. Opt into `preflight?: :inspect` for isolated inspection
during ordinary planning. Use `preflight?: false` to omit the automatic step.
Impact still observes dependencies to decide whether validation can be reused.

Impact plans preflight before the pipeline runs. At readiness it rechecks each
scheduled acquisition against its mapped target. If dependencies are now
present, it omits acquisition unless forced. Unknown state omits automatic
acquisition even under force. Neither reason for skipping preflight establishes
a pass. Schedule an explicit acquisition after a task that may add a dependency
or remove a checkout. An explicit task can run even when discovery is unknown.

## Pipelines and evidence

Pass the ordered tasks to `Blitz.MixWorkspace.Impact.run_many!/3`. Supply task
names as atoms. Use `{task, args}` to append arguments or `{task, args, opts}`
for per-task options. Put `runner:` on the invocation.

```elixir
Blitz.MixWorkspace.Impact.run_many!(
  workspace,
  [
    :deps_get,
    {:format, ["--check-formatted"]},
    :compile,
    :test,
    {:credo, ["--strict"]},
    :dialyzer,
    :docs
  ],
  runner: [budget: [cpu: 2]]
)
```

This example assumes the named tasks are configured and the format task has
`args: ["format"]`. Compatible validation stages pipeline by command ID.
Conventional acquisition runs in a separate batch and can overlap across
independent projects. A mutating formatter, an overridden Mix alias or an
unrecognized command normally runs alone. Blitz checks literal alias keys
without starting a VM solely to classify stages. A stage that may write
forms a boundary, though compatible commands within it can overlap.

After a writer finishes, Blitz classifies the following commands again. If
discovery reveals a writer among commands admitted together, Blitz releases
its reservation, waits for active work to finish, observes again and retries
it alone. The first attempt neither launches the writer nor revokes its pass.
A failure stops the pipeline at the batch boundary. With
`runner: [fail_fast?: false]`, independent commands can finish the current
batch. Different IDs that share writable paths must still be safe to overlap.

Blitz normally checks for a skip before reserving command resources. If a
command needs to run and can start immediately, the worker can use that
observation. After an admission wait it takes a fresh one. A clean pipeline
manifest can bypass scheduling only after Blitz verifies the current commands
and their pass records. Verification stops at the first mismatch, so the
scheduler may need to observe that command again.

Before executing a reusable command with known inputs, Blitz revokes the
previous pass for that exact state. A new pass requires exit status zero, the
same known inputs before and after execution, materialized dependencies and the
declared paths. If the inputs change during a successful run, the record
carries status `"unverified"` and cannot authorize a skip. See
[Test state](test_state.md) for historical passes and revocation when inputs
are unknown.

`run!/4` returns one summary and `run_many!/3` returns one per task
specification in order. Dry runs report `selected`, `skipped` and `total`.
Execution summaries also include `executed_results`, with result IDs,
task-state hashes, status and execution metadata. Failures raise `Blitz.Error`.
A plan gives each decision as `:run`, `:skip` or `:force_run`. For a skip,
`coverage_source` identifies the exact pass, clean baseline or preflight check.
For selected work it can identify a changed file, absent coverage, missing
inputs or outputs, preflight, force or unverifiable inputs or semantics.

## Describe additional inputs and outputs

```elixir
[
  test: [
    args: ["test"],
    mix_env: :test,
    inputs: ["integration/schema.sql"],
    required_outputs: ["_build/test/lib/my_app/ebin"]
  ]
]
```

Here a change to the schema invalidates the test pass, and a missing `ebin`
directory prevents a skip. Task `inputs` are file or directory paths relative
to the command's working directory. Workspace `inputs` resolve from the
workspace root and extend every selected task. `requires` names prerequisite
paths that must exist to launch the command. `required_outputs` checks for
presence before reuse and after success. Blitz neither verifies the contents
of those outputs nor restores them. Name individual files when a downstream
step needs more than the directory.

A string `evidence` value can identify a version of custom task semantics. For
an alias or a wrapper to qualify as validation, its task must declare
`read_only?: true` and identify everything the command reads. For non-Mix
wrappers Blitz then uses the configured task family. Set `read_only?: false` to
run a task as an exclusive writer. A mutating `mix format`, including
conflicting check flags, is always a writer. For checks that depend on an
untracked service or continue working after the command exits, a previous pass
cannot establish the current result.

By default Blitz hashes the effective child environment. If you can account
for which inherited variables your tasks and their configuration read, set
workspace or task `env_inputs` to scope that hash. See [Test state](test_state.md)
for protected variables and [Downstream integration](downstream_integration.md)
for mapping commands and isolating concurrent jobs.
