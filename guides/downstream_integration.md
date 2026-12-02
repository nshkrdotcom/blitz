# Downstream integration

A consumer can keep its usual `mix ci` entry point. Add Blitz as a tooling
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
stage. Each ID identifies one shard and each file list goes to Mix as separate
arguments.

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
Separate worker-count heuristics and `max_concurrency` settings are redundant
once Blitz admits the whole plan. Keep any isolation steps and release checks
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
`{module, function, extra_args}`. Blitz passes the context first. The returned
key/value pairs override the isolation settings, and a nil value removes a
variable. For example, this task supplies a separate database name to each
project's tests.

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

Ordinary preflight reads literal configuration and checks the filesystem.
It can use fixed lockfile and deps paths from literal attributes and data-only
helpers to bootstrap missing checkouts. Set `preflight?: :inspect` for a task
whose dynamic paths need isolated evaluation, or `preflight?: false` to
schedule the task without automatic acquisition. Keep a configured
`:deps_get` task if the project needs custom acquisition. The fallback is
`mix deps.get`. The consumer chooses dependency sources. Include custom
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

An Impact `command_mapper` receives each original command once. It can supply
a wrapper, change directories or rename IDs. IDs must remain unique within a
stage and stable across commands that share predecessor ordering. Automatic
acquisition takes the target's mapped ID and working directory. The target's
environment wins on shared keys, including removals, while acquisition-only
keys survive. Explicit acquisition tasks keep their own mapped context.
Blitz updates inferred estimates for the mapped executable and arguments.
Explicit estimates survive mapping.

A wrapper with unknown semantics runs alone. To make a validation wrapper
eligible for reuse, declare `read_only?: true` and include any extra inputs
it reads. An `evidence` string alone does not make that promise. Run Impact
with `force: true` to refresh a pass. Use an ordinary workspace run when CI
needs to execute without publishing or revoking Impact evidence.

On the command line, bare positional child arguments may precede `--`. Put
child flags after it on the Impact CLI. For example:

```sh
mix blitz.workspace.impact test test/core_test.exs -- --seed 0
```

Before switching CI, run the consumer’s real workload. Check one clean rerun,
a dirty path dependency, a changed source overlay, a forced run and a failing
predecessor. Verify which projects actually ran and that their writable paths
stay isolated. When comparing scheduling policies, record wall time and memory
pressure on the same workload. See [Impact CI](impact_ci.md) for conditions on
reuse and [Resource scheduling](resource_scheduling.md) for process limits.
