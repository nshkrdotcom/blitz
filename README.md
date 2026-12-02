# Blitz

<p align="center"><img src="assets/blitz.svg" alt="Blitz logo" width="200" /></p>
<p align="center">
  <a href="https://hex.pm/packages/blitz"><img src="https://img.shields.io/hexpm/v/blitz.svg" alt="Hex version" /></a>
  <a href="https://hexdocs.pm/blitz/"><img src="https://img.shields.io/badge/hex-docs-blue.svg" alt="HexDocs" /></a>
</p>

[MIT license](LICENSE)

Resource-aware local command execution for Elixir tooling and Mix workspaces.
Blitz has one scheduler for independent commands, per-project pipelines,
and impact-aware CI. It is not a distributed job system, build cache, or release
qualification engine.

## Performance compared with v0.5.0

Matched local benchmarks show **30.8% less operation time for 100 short
commands under default admission and 34.4% less under an explicit budget**.
Ordinary Mix compilation and pinned dependency acquisition remain broadly
comparable. Impact's stronger evidence verification has a measurable cost.

| Workload | v0.5.0 | v0.6.0 | Paired change |
| --- | ---: | ---: | ---: |
| 100 commands, default | 105.1 ms | 72.9 ms | -30.8% |
| 100 commands, explicit budget | 190.8 ms | 123.2 ms | -34.4% |
| Ordinary workspace, default | 776.8 ms | 762.6 ms | -1.8% |
| Ordinary workspace, explicit budget | 1,126.2 ms | 1,136.2 ms | -0.4% |
| Pinned Git acquisition | 714.5 ms | 723.5 ms | +3.9% |
| Literal Impact, cold | 809.5 ms | 848.9 ms | +6.5% |
| Literal Impact, warm | 9.3 ms | 51.5 ms | +465.6% |
| Literal Impact, dirty | 456.5 ms | 460.5 ms | +0.3% |
| Literal Impact, forced | 823.4 ms | 818.7 ms | +4.7% |
| Literal Impact, A-B-A | 8.7 ms | 51.9 ms | +471.6% |
| Dynamic Impact, cold | 830.5 ms | 1,663.0 ms | +105.4% |
| Dynamic Impact, warm | 8.0 ms | 606.2 ms | +7614.7% |
| Dynamic Impact, dirty | 457.2 ms | 804.8 ms | +75.5% |
| Dynamic Impact, forced | 823.7 ms | 1,665.0 ms | +102.3% |
| Dynamic Impact, A-B-A | 8.5 ms | 606.7 ms | +6647.3% |

Median operation times from seven alternating matched pairs per scenario
(98 accepted runs, 14 excluded warmups). For each pair, the percentage change
is 100 × (candidate time / release time − 1). The table reports the median
of those changes separately from the median time for each revision.
Small differences should not be interpreted as established speedups.

Unlike v0.5.0's clean-manifest shortcut, v0.6.0 freshly verifies command
identity, observed inputs, dependency materialization, declared output presence
and the exact pass record before
skipping. Nonliteral Mix configuration requires fresh isolated evaluation.
The dynamic fixture has one project with a computed version expression;
its results illustrate that inspection cost, not a universal dynamic-workspace
performance estimate.

Measured on Linux x86_64 (WSL2), Elixir 1.20.5 / OTP 29.1.2, four BEAM
schedulers, without GNU group supervision. Each compared workload performed
the expected real work. These are operation timings, not whole-process or
memory improvement claims. See [Benchmarking](guides/benchmarking.md) for
exact revisions, whole-process measurements and reproduction.

## Install

```elixir
{:blitz, "~> 0.6.0", runtime: false}
```

Requires Elixir `~> 1.18` (1.18 or later in the 1.x series) and compatible OTP. Blitz has no third-party
runtime dependencies or native compilation requirements. Ordinary execution
does not require GNU timeout or kill;
finite execution deadlines retain their conditional GNU-tool support. Until
publication, use a local path dependency for this source.

Use `runtime: false` for tooling. Restrict environments only when every caller
is confined to those environments. Tooling-only consumers with narrow Dialyzer
PLTs may need `:blitz` in `plt_add_apps`.

## Run commands

```elixir
commands =
  for project <- ["apps/core", "apps/web"] do
    Blitz.command(id: project, command: "mix", args: ["test"], cd: project)
  end

Blitz.run!([%{commands: commands}])
```

Every run is a stage plan. One stage is an independent command batch; multiple
stages pipeline by command id. An id must be unique within its stage. The next
command of that id starts only after the earlier command succeeds. Independent
ids can overlap, even across stages.

```elixir
projects = ["apps/core", "apps/web"]

stages =
  for task <- ["compile", "test"] do
    %{commands: Enum.map(projects, fn project ->
      Blitz.command(id: project, command: "mix", args: [task], cd: project)
    end)}
  end

Blitz.run!(stages)
```

`Blitz.run/2` returns `{:ok, grouped_results}` or
`{:error, %Blitz.Error{}, grouped_results}`. Results follow input order within
stages; commands blocked by a predecessor or left pending have no result. Startup and
admission failures have their own results. A failed id blocks its
later commands; unrelated ids continue by default. Set `fail_fast?: true` to
stop admitting work after the first failure. Already running commands finish.
`run!/2` raises the aggregated error.

Commands take explicit argv, working directory, environment overrides, and an
optional `output_path`. Logs stream with command labels, retain bounded tails,
and report progress every ten seconds. For quiet automation use
`announce?: false, emit_output?: false`.

Unix commands and Mix inspectors receive EOF on stdin through a fixed shell
exec redirection. Arguments remain separate, but exact OS environment
and native executable-format semantics are not guaranteed. Use executables
or scripts with valid shebangs; see
[execution limits](guides/resource_scheduling.md#failure-and-deadlines).

## Automatic resource scheduling

No worker counts are required. The scheduler detects CPU availability and
memory headroom, accounts for all stages together, and fills compatible work
as reservations are released. `Command.resources` contains resolved CPU, memory
and priority estimates; `Command.demand!/2` resolves executable defaults and
`Command.demand!/3` also accepts argv for task-specific estimates. Inferred
estimates are recalculated for mapped commands, while explicit overrides remain
in effect. Fractional CPU demands and quotas are supported.
For atypical workloads, declare estimates, not host-specific concurrency:

```elixir
Blitz.command(
  id: "qualification",
  command: "mix",
  args: ["test", "--only", "integration"],
  resources: [cpu: 3, memory_mib: 1536, priority: 10]
)
```

Linux detects inherited CPU affinity, visible cgroup v1/v2 CPU quotas, and
live memory headroom (accounting for reclaimable `inactive_file` cache).
Darwin uses scheduler capacity and available-page estimates. CPU and memory
reservations are advisory admission budgets across all platforms: children
inherit the caller's OS constraints and the kernel schedules runnable threads
across available CPUs without pinning. An explicit budget such as
`budget: [cpu: 2, memory_mib: 2048]` lowers admission capacity when necessary.
See [Resource scheduling](guides/resource_scheduling.md) for the precise
contract and limitations, including timeouts and process groups.

## Mix workspace

In the root project's `mix.exs` project configuration:

```elixir
blitz_workspace: [
  root: __DIR__,
  projects: [".", "apps/*"],
  tasks: [
    deps_get: [args: ["deps.get"], preflight?: false],
    compile: [args: ["compile", "--warnings-as-errors"]],
    test: [args: ["test"], mix_env: "test"],
    dialyzer: [args: ["dialyzer"], resources: [cpu: 3, memory_mib: 2048]],
    docs: [args: ["docs", "--warnings-as-errors"]]
  ]
]
```

Run `mix blitz.workspace test`. Project specs can include sibling checkouts.
Ordinary workspace planning reads literal configuration and filesystem state
without evaluating project code. It schedules acquisition for known missing
materialization, including fixed-path lockfile/bootstrap cases with literal
path attributes or data-only helpers.
For nonconventional dynamic paths, `preflight?: :inspect` explicitly enables
bounded isolated discovery; `preflight?: false` disables preflight. Failed or
expired discovery never authorizes acquisition by itself. Workspace execution
isolates deps and build paths, sets `MIX_ENV`
explicitly, and clears `HEX_API_KEY` by default (`isolation.hex_home` is opt-in). Task `env` accepts a function of the project/task
context or an MFA for explicit additional environment values. Task names are
atoms in configuration. The scheduler never chooses dependency sources.

`mix blitz.workspace.impact test --dry-run` explains which task states already
have passing coverage. `Blitz.MixWorkspace.Impact.run_many!/3` plans multiple
families and checks reusable evidence at command readiness. Blitz automatically
discovers local dependencies and applies task-specific input profiles; no
duplicate dependency graph or mandatory semantic key is needed for conventional
Mix tasks. Literal data-only helpers need no inspector. Dynamic discovery
is isolated and shares a bounded planning budget; readiness observations
have their own bound. Unknown writers are fenced. If actual discovery changes
a command's scheduling classification, the scheduler drains active work and
retries it exclusively before launch. Exact historical passes, clean baselines and verified pipeline
manifests remain available. A failed or interrupted attempt cannot resurrect a
revoked pass through a baseline or manifest. Ordinary workspace execution does
not enter the evidence path. See the
[Impact CI](guides/impact_ci.md), [Test state](guides/test_state.md), and
[Downstream integration](guides/downstream_integration.md) guides.

Use `mix blitz.workspace test --blitz-cpu 1.5 -- --seed 0` to set a runner
ceiling without rewriting child arguments. The new evidence store starts at
`.blitz/state`; older evidence data is not read or migrated. Compact history
is pruned after recorded work or manifest publication, with configurable
limits. All valid historical passes and manifests are retained by default;
set finite `keep_per_task` and `keep_manifests` limits to bound their growth.
Manual `mix blitz.test_state.prune` remains available. Workspace or task `env_inputs`
can explicitly scope inherited environment identity (for example
`{:except, ["CI_JOB_ID"]}`) without changing the child environment. The default
hashes the complete effective environment before platform launch normalization.

## Breaking changes from 0.4.x

- `Blitz.run/2` and `run!/2` now accept stages and return grouped results.
- `run_stages/2` and `run_stages!/2` are removed.
- Remove workspace `parallelism`, all `max_concurrency` settings, multipliers,
  overrides, and Blitz-specific `-j` flags. Use workload `resources` only when
  defaults are unsuitable. No compatibility adapters are provided.
- Use `fail_fast?: true` when a caller requires stopping new independent work
  after the first failure. Workspace and impact entry points use this policy.

## Development

```bash
mix format
mix compile --warnings-as-errors
mix test --warnings-as-errors --include slow
mix credo --strict
mix dialyzer
mix docs --warnings-as-errors
```

The default `mix test` runs the fast suite. Use `mix test --include slow`
to run the complete suite or `mix test --only slow` for the slower native
integration and deadline tests. CI always includes slow tests.

See the [changelog](CHANGELOG.md) for version history.
