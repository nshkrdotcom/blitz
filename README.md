# Blitz

<p align="center"><img src="assets/blitz.svg" alt="Blitz logo" width="200" /></p>
<p align="center">
  <a href="https://hex.pm/packages/blitz"><img src="https://img.shields.io/hexpm/v/blitz.svg" alt="Hex version" /></a>
  <a href="https://hexdocs.pm/blitz/"><img src="https://img.shields.io/badge/hex-docs-blue.svg" alt="HexDocs" /></a>
</p>

Blitz 0.6.0 runs local commands and isolated Mix workspace pipelines under one
resource-aware scheduler. It can reuse passing evidence for the exact current
semantic inputs of a task. It is not an artifact cache, sandbox, distributed
scheduler or release qualification engine.

> **Breaking changes in 0.6.0 for Impact users.** The v3 evidence store starts
> cold. Baseline and manifest skips are removed, some plan and summary fields
> have changed, and environment callbacks and command mappers need explicit
> keys for evidence reuse. See [Migrating to 0.6.0](guides/migration_0_6.md)
> before upgrading.

## Install

```elixir
{:blitz, "~> 0.6.0", runtime: false}
```

Use `runtime: false` for tooling. Restrict dependency environments only when every
caller uses those environments. Consumers with narrow Dialyzer PLTs may need
`:blitz` in `plt_add_apps`. Blitz has no third-party runtime dependencies.

## Run commands

```elixir
commands = for project <- ["apps/core", "apps/web"] do
  Blitz.command(id: project, command: "mix", args: ["test"], cd: project)
end
Blitz.run!([%{commands: commands}])
```

Every run accepts a stage plan. An ID must be unique within a stage. Repeating
an ID across stages forms a chain; its next command waits for its immediate
predecessor to succeed. Independent IDs can overlap across stages.

```elixir
projects = ["apps/core", "apps/web"]
stages = for task <- ["compile", "test"] do
  %{commands: Enum.map(projects, fn project ->
    Blitz.command(id: project, command: "mix", args: [task], cd: project)
  end)}
end
Blitz.run!(stages)
```

`Blitz.run/2` returns `{:ok, grouped_results}` or
`{:error, %Blitz.Error{}, grouped_results}`. Results preserve stage and input
order, including empty groups. Only actual executions and admission failures
appear. Failure blocks successors with the same ID. Raw runs continue unrelated
work by default; `fail_fast?: true` stops new launches while active children
finish. `run!/2` raises the aggregate error.

Commands accept an executable, argv, cwd, explicit environment overrides and an
optional `output_path`. The original combined stdout/stderr bytes go to that
file. The result retains at most 50 completed lines, each bounded to 16 KiB plus
a truncation marker. `duration_ms` measures execution; `queue_wait_ms` is separate.
Use `announce?: false, emit_output?: false` for quiet runs. Display settings never
change the child executable, argv, environment or BEAM flags.

## Resource admission

Normal usage requires no worker counts or machine-specific task settings.
Blitz detects OS CPU capacity, Linux affinity and visible fractional cgroup
quotas independently of the parent BEAM scheduler count. It retains full peak
memory estimates until completion, checks fresh headroom, and can recover when
headroom increases. Resource estimates describe work; they are not measured RSS.

```elixir
Blitz.command(id: "large-tests", command: "mix", args: ["test"],
  resources: [cpu: 3, memory_mib: 1536, priority: 10])
Blitz.run!(stages, diagnostics: :summary)
# An intentional admission ceiling, when one is needed:
Blitz.run!(stages, budget: [cpu: 2, memory_mib: 2048])
```

Admission is advisory, without CPU pinning or hard RSS enforcement. Known
infeasible estimates fail promptly. Temporary memory shortage retries with one
run-wide allowance of 15 seconds spent waiting with no active work. Unsupported
memory telemetry uses serial admission or an explicit caller budget; losing
previously valid or required telemetry holds new launches until recovery or the
bounded wait expires. The available-memory reserve is 15%.

`elastic_cpu?: true` enables the implemented experimental Linux CPU policy.
It requires matching utilization and pressure observations, two healthy
confirmation intervals, and an envelope of at most 1.5 times nominal CPU weight.
It is **disabled by default**, never bypasses an explicit CPU ceiling or memory
admission, and falls back to nominal admission when telemetry is unsuitable.
See [Resource scheduling](guides/resource_scheduling.md) for all formulas,
thresholds, retry behavior, process cleanup and limitations.

## Mix workspaces

Add to the root project's `project/0` configuration:

```elixir
blitz_workspace: [
  root: __DIR__,
  projects: [".", "apps/*"],
  tasks: [
    deps_get: [args: ["deps.get"], preflight?: false],
    format: [args: ["format", "--check-formatted"]],
    compile: [args: ["compile", "--warnings-as-errors"]],
    test: [args: ["test"], mix_env: "test"],
    dialyzer: [args: ["dialyzer"]],
    docs: [args: ["docs", "--warnings-as-errors"]]
  ]
]
```

```sh
mix blitz.workspace test
mix blitz.workspace test --blitz-cpu 2 -- --seed 0
mix blitz.workspace.impact test --dry-run --explain -- --seed 0
mix blitz.workspace.impact test --force --blitz-timeout 120000 -- --seed 0
```

Project specs support sibling checkouts. Workspace commands isolate deps and
build paths, set `MIX_ENV` explicitly and unset `HEX_API_KEY` by default. A custom
`HEX_HOME` is opt-in. Duplicate directory aliases are rejected. Static `env`
pairs, a unary callback or an MFA can provide explicit overrides; the last value
wins, including `nil` to unset. Callback evidence requires a stable `cache_key`; `read_only?: true` can
declare mutation scope without enabling reuse.

The `/4` API accepts all raw runner options:

```elixir
Blitz.MixWorkspace.run!(workspace, :test, [], timeout: 120_000)
Blitz.MixWorkspace.Impact.run_many!(workspace, [:compile, :test],
  runner_opts: [fail_fast?: true, diagnostics: :summary])
```

Workspace and impact runs default to fail-fast, with an explicit override
available. Both CLI tasks recognize reserved `--blitz-*` options before the
first literal `--`, before or after the task name. Plain workspace preserves
remaining child tokens in order. Impact accepts only one task and recognized
options before `--`; typos and extra positional arguments are errors. The
suffix after `--` is forwarded verbatim.

## Exact evidence and prerequisites

An impact skip requires complete current inputs, an exact current passing v3
record, the required materialized dependencies, and no force/opt-out. Root Git
cleanliness alone cannot skip anything. Recursive local and external path
inputs, lock/config changes, actual effective argv and selected environment and child toolchain
identity participate. Unknown inspection runs without reusable evidence. Conventional configuration
inputs are guarded by default; use per-project `extra_config_inputs` for
additional configuration reads. Guarded metadata is reused; distinct cache misses use admitted fresh subprocesses.
Task evidence always observes current validation inputs.

Live runs schedule observations without a full preliminary impact plan.
Independent preparation and verification share the normal resource budget.
Current task inputs are still observed at readiness and after execution.
Local configuration observations can be reused across invocations; they are
not passing evidence. See the optional `extra_config_inputs` contract in
[Test state](guides/test_state.md). Stable validation requires equal known
before/after input identities. A formatter that writes
files always runs and cannot certify the resulting tree as tested. Standard
`deps.get` has a narrower post-acquisition contract: verified declarations,
resolved lock and applicable physical checkouts may produce a post-state record.
Only real missing prerequisites enter the common scheduler at task readiness;
equivalent already-materialized scopes do not fetch repeatedly.

Passing validation does **not** promise `_build`, a PLT or generated docs still
exist. A producer may declare `required_outputs: ["_build/my-output"]` to bind
reuse to the current content of specific generated files. Missing or changed
outputs require execution; Blitz never restores artifacts. For undeclared
outputs, use `cache?: false`, force, or bootstrap outside impact. Consumers must declare arbitrary
external/ignored inputs, mutable services and callback semantics, or disable
reuse. Keep inputs stable while validating; pre/post checks are not filesystem
snapshot isolation and cannot detect arbitrary edit-and-revert races.

Read [Impact CI](guides/impact_ci.md), [Test state](guides/test_state.md), and
[Downstream integration](guides/downstream_integration.md) for practical contracts.

## Migration and development

Run the Linux qualification from a clean commit with
`bash scripts/qualify-release.sh`. The benchmarking guide describes the
native asdf toolchains, checkpoints, benchmark acceptance and failure logs.

0.6.0 starts a cold v3 store, removes root-clean/baseline/manifest authorities,
requires explicit consumer invalidators and callback keys, includes acquisition
lock identity, and preserves the exact requested toolchain. Use explicit
`color: true` or child color flags when wanted. See
[Migrating to 0.6.0](guides/migration_0_6.md); older stage-API changes remain in the
[changelog](CHANGELOG.md).

```sh
bash scripts/ci.sh
bash scripts/smoke_examples.sh
mix run examples/raw.exs
mix run examples/workspace.exs
```

The canonical CI script runs formatting verification, warning-free compilation
and tests, strict Credo, Dialyzer, documentation, real examples and package
inspection. [Measuring Blitz](guides/benchmarking.md) documents reproducible
measurements and the implemented harness. No performance improvement is claimed
without equivalent-work measurements.

MIT licensed. See [CHANGELOG.md](CHANGELOG.md).
