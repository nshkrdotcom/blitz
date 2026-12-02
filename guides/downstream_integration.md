# Downstream integration

Keep the project's existing `mix ci` entry point. Add Blitz as a tooling
dependency, then have that entry point build a stage plan or run configured
workspace tasks. To develop both projects together, use a path dependency
and recompile it when the sibling checkout changes.

```elixir
{:blitz, path: "../blitz", runtime: false}
```

After publication, replace the path with `{:blitz, "~> 0.6.0", runtime: false}`
and run `mix deps.get`. Restrict the dependency with `only:` if all callers
run in those environments. If the consumer maintains a narrow Dialyzer PLT,
it may need `:blitz` in `plt_add_apps`.

## Independent test shards

When the consumer already splits tests into shards, put the shards in one
stage. Give each shard its own ID and pass its test files as separate arguments.

```elixir
commands =
  for {id, files} <- shards do
    Blitz.command(id: id, command: "mix", args: ["test" | files], cd: project_root)
  end

Blitz.run!([%{commands: commands}])
```

This example assumes the shards can run concurrently in the same project.
Isolate writable build paths, databases, ports and application state as your
suite requires. Blitz can generate a deterministic byte-bounded name with
`Blitz.MixWorkspace.hashed_project_name/3`, for instance for a project-local
database. If a wrapper script prepares the shard before starting Mix, set
`resources` for the test workload. Otherwise a generic shell executable gets
the small default estimate.

Use additional stages for dependencies between commands. When a project's
tests require its compile to succeed, give both commands the same ID.
Blitz schedules the whole plan, so remove the old worker counts and
`max_concurrency` settings. Keep any isolation steps and release checks
on which the consumer depends.

## Workspace configuration

Workspace project specs accept paths and globs, including sibling checkouts.
Blitz keeps directories containing `mix.exs` in configured order. The default
is `projects: ["."]`. For each child, Blitz sets `MIX_ENV` from the parent
`Mix.env()` unless the task specifies `mix_env`. By default, `MIX_DEPS_PATH`
points to that project's `deps` and `MIX_BUILD_PATH` to `_build/<env>`.
The normal Hex cache is shared. Set `isolation.hex_home` to a relative path
for project-local Hex homes. The default `isolation.unset_env` removes
`HEX_API_KEY`.

Task `env` accepts a one-argument function, `{module, function}` or
`{module, function, extra_args}`. Blitz passes the project and task context as
the first argument. The returned key/value pairs override the isolation
settings, and a nil value removes a variable. For example, this task supplies a
separate database name to each project's tests.

```elixir
[
  args: ["test"],
  mix_env: :test,
  env: fn %{project_path: path} ->
    [{"TEST_DATABASE", Blitz.MixWorkspace.hashed_project_name("ci", path)}]
  end
]
```

For ordinary execution, `Blitz.MixWorkspace.run!(config, task, args, opts)`
plans the task, runs it, and returns `:ok` on success. Pass runner options
directly. `Blitz.MixWorkspace.plan/3` returns stages if the consumer needs
to inspect or adapt the plan itself. It takes no runner options. Options
passed to a subsequent `Blitz.run!/2` apply only to execution, and that raw
entry point defaults to `fail_fast?: false`.

Both workspace CLIs accept `--blitz-cpu` and `--blitz-memory-mib` for budget
ceilings. `--blitz-timeout` limits each executing command, while
`--blitz-memory-wait-timeout` limits an idle scheduler's wait for memory.
Both take milliseconds. The execution timeout also accepts `infinity`.
For boolean controls use `--blitz-fail-fast`, `--blitz-announce`,
`--blitz-emit-output` or `--blitz-prefix-output`, or their `--no-blitz-...`
forms.

Ordinary preflight reads literal configuration and checks the filesystem
when building the plan. Fixed lockfile and deps paths, including those from
literal attributes and data-only helpers, can establish that a checkout is
missing. Ordinary execution runs the acquisition commands in that plan.
Impact rechecks a planned acquisition when it becomes ready. Set `preflight?: :inspect` for a task
whose dynamic paths need isolated evaluation, or `preflight?: false` to
schedule the task without automatic acquisition. Keep a configured
`:deps_get` task if the project needs custom acquisition. The fallback is
`mix deps.get`. Keep dependency source selection in the consumer. Include custom
source-selection overlays in workspace `inputs` or `impact_policy`'s
`workspace_invalidators` so a change invalidates Impact results.

## Reusable CI results

Use `Blitz.MixWorkspace.Impact.run_many!/3` to record results across an ordered
pipeline. The invocation takes common `runner:` options. For example, this
runs compilation across the workspace and limits tests to one configured
project path.

```elixir
Blitz.MixWorkspace.Impact.run_many!(
  workspace,
  [:compile, {:test, [], only_projects: ["apps/core"]}],
  runner: [budget: [cpu: 2]]
)
```

An Impact `command_mapper` receives each original command once. It can supply a
wrapper, change directories or rename IDs. IDs must remain unique within a
stage and stable across commands that share predecessor ordering. Automatic
acquisition takes the target's mapped ID and working directory. The target's
environment wins on shared keys, including removals, while acquisition-only
keys survive. An explicit acquisition task keeps its own mapped context. Blitz
updates inferred estimates for the mapped executable and arguments and
preserves any explicit estimates.

A wrapper with unknown semantics runs alone. To make a validation wrapper
eligible for reuse, declare `read_only?: true` and include any extra inputs
it reads. An `evidence` string alone does not make that promise. Run Impact
with `force: true` to refresh a pass. Use an ordinary workspace run when CI
needs to execute without publishing or revoking Impact evidence.

On the Impact CLI, a test filename can precede `--`. Mix resolves it in
each selected project's working directory, so the example assumes each
project has `test/core_test.exs`. Child flags such as `--seed` belong after
the separator.

```sh
mix blitz.workspace.impact test test/core_test.exs -- --seed 0
```

Before switching CI, run the consumer's real workload. Check one clean rerun,
a dirty path dependency, a changed source overlay, a forced run and a failing
predecessor. Verify which projects actually ran and that their writable paths
stay isolated. When comparing scheduling policies, record wall time and memory
pressure on the same workload. See [Impact CI](impact_ci.md) for conditions on
reuse and [Resource scheduling](resource_scheduling.md) for process limits.
