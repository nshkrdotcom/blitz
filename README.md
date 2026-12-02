# Blitz

<p align="center"><img src="assets/blitz.svg" alt="Blitz logo" width="200" /></p>
<p align="center">
  <a href="https://hex.pm/packages/blitz"><img src="https://img.shields.io/hexpm/v/blitz.svg" alt="Hex version" /></a>
  <a href="https://hexdocs.pm/blitz/"><img src="https://img.shields.io/badge/hex-docs-blue.svg" alt="HexDocs" /></a>
</p>

[MIT license](LICENSE)

Blitz runs local commands in parallel within a shared CPU and memory budget.
You can run a batch from Elixir or configure a Mix workspace to compile and
test several projects. For CI, Blitz provides impact analysis through its
`Blitz.MixWorkspace.Impact` module, which determines whether tasks need to run
or can reuse verified passing results.

## Performance compared with v0.5.0

These measurements describe candidate `b1406ba`, before the nested-input fingerprint fix. The corrected candidate has not yet been benchmarked.

In a local benchmark, running 100 short commands took 30.8% less time with
default settings and 34.4% less with an explicit budget. Workspace compilation
and pinned Git acquisition took broadly similar times across releases. Impact
spent longer verifying previous passes, especially for dynamic Mix projects.

| Workload | v0.5.0 | v0.6.0 (pre-fix) | Paired change |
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

The time columns give each revision's median across seven runs. The last
column gives the median of the seven paired percentage changes, each computed
as 100 × (candidate time / release time − 1). For ordinary compilation under
an explicit budget, the displayed median rose slightly even though the median
paired change was −0.4%. Differences this small do
not establish a speed advantage.

The seven scenarios accounted for 98 accepted runs and 14 excluded warmups.
Both revisions ran the expected commands. On a warm Impact run, v0.5.0 could
accept a clean manifest. Version 0.6.0 checks the current command, observed
inputs, dependency state, declared output paths and exact pass record. One
project in the dynamic fixture computes its version in `mix.exs`, which also
requires isolated inspection. Even though both versions skipped all three
compiles, median time rose from 8.0 to 606.2 ms in that fixture.

These operations were timed inside the VM on Linux x86_64 (WSL2) with Elixir
1.20.5, OTP 29.1.2, four BEAM schedulers and no GNU group supervision. For
whole-process wall and CPU times, individual samples and reproduction
instructions, see [Benchmarking](guides/benchmarking.md).

## Install

To try the candidate, add the sibling checkout to `deps/0` in `mix.exs`
and run `mix deps.get`.

```elixir
{:blitz, path: "../blitz", runtime: false}
```

After publication, use `{:blitz, "~> 0.6.0", runtime: false}` for the Hex
dependency. Blitz is pure Elixir/OTP, with no third-party runtime dependencies
or native build step. It requires Elixir 1.18 or newer in the 1.x series and a
compatible OTP release. Ordinary execution uses OTP ports. Finite command
deadlines on Unix require GNU `timeout` and an external `kill` executable.

## Run a batch or a pipeline

Put independent commands in one stage. For example, these projects can run
their tests at the same time if each has its own test environment.

```elixir
commands =
  for project <- ["apps/core", "apps/web"] do
    Blitz.command(id: project, command: "mix", args: ["test"], cd: project)
  end

Blitz.run!([%{commands: commands}])
```

To compile each project before testing it, put compilation and testing in
successive stages and use the same ID for both commands in each project.

```elixir
projects = ["apps/core", "apps/web"]

stages =
  for task <- ["compile", "test"] do
    commands =
      for project <- projects do
        Blitz.command(id: project, command: "mix", args: [task], cd: project)
      end

    %{commands: commands}
  end

Blitz.run!(stages)
```

`apps/core` can start its tests while `apps/web` is still compiling. A failed
compile blocks later commands with that ID. Independent work continues by
default. Set `fail_fast?: true` to stop admitting new commands after a failure.
In either case, commands already running can finish. IDs must be unique within
a stage.

`Blitz.run/2` returns `{:ok, grouped_results}` or
`{:error, %Blitz.Error{}, grouped_results}`. Each stage has its own result
list in input order. Startup and admission failures appear in that list.
Commands left pending after a failure have no entry. `Blitz.run!/2` returns the
grouped results on success and raises the aggregate error on failure.

Blitz streams labeled output, keeps a bounded tail in each result and reports
progress every ten seconds. Set `announce?: false, emit_output?: false` for a
quiet run. To keep all output, set `output_path` on the command. On Unix,
commands receive EOF on stdin. For executable lookup, environment handling and
process supervision, see [Resource scheduling](guides/resource_scheduling.md).

## Resource estimates

All stages share one budget. Linux capacity reflects inherited CPU affinity,
visible cgroup quotas and available memory. macOS uses scheduler capacity and
available pages. A reservation controls when Blitz starts a command. The OS
still schedules the child across its permitted CPUs and controls its memory.

For a task with unusually heavy integration tests, supply estimates for the
work it does. Use a runner budget such as `budget: [cpu: 2, memory_mib: 2048]`
to limit the whole run. CPU weights can be fractional.

```elixir
Blitz.command(
  id: "qualification",
  command: "mix",
  args: ["test", "--only", "integration"],
  resources: [cpu: 3, memory_mib: 1536, priority: 10]
)
```

You can inspect the resolved estimates in the command's `resources` field.

## Run Mix workspace tasks

Add `blitz_workspace: workspace()` to the root project's `project/0` keyword
list. This example assumes the root is an independent Mix project. For an
umbrella, list the child projects without adding the umbrella root itself.

```elixir
defp workspace do
  [
    root: __DIR__,
    projects: [".", "apps/*"],
    tasks: [
      deps_get: [args: ["deps.get"], preflight?: false],
      compile: [args: ["compile", "--warnings-as-errors"]],
      test: [args: ["test"], mix_env: :test],
      dialyzer: [args: ["dialyzer"], resources: [cpu: 3, memory_mib: 2048]],
      docs: [args: ["docs", "--warnings-as-errors"]]
    ]
  ]
end
```

Task names are atoms. Run `mix blitz.workspace test` to execute the configured
test task in each project. By default, each child uses its project's deps
and build paths and receives an explicit `MIX_ENV`. Blitz removes `HEX_API_KEY`
from the child environment. Before
launch, it checks literal Mix configuration and the filesystem for missing
dependencies. A task can opt into isolated dynamic discovery with
`preflight?: :inspect` or disable preflight with `preflight?: false`.

Runner options precede the separator. Arguments after it go directly to the
child. This example caps the CPU budget and fixes the ExUnit seed.

```sh
mix blitz.workspace test --blitz-cpu 1.5 -- --seed 0
```

Ordinary workspace runs execute the selected tasks every time. Use Impact to
inspect the plan or record results for reuse.

```sh
mix blitz.workspace.impact test --dry-run
mix blitz.workspace.impact test
```

Impact discovers local dependencies, follows task-specific inputs and checks
for a pass that matches the command and its inputs. Unknown inputs prevent
reuse. See [Impact CI](guides/impact_ci.md) for input coverage, including a
tests inside nested Mix fixtures, and
[Downstream integration](guides/downstream_integration.md) for CI pipelines.

## Upgrading

When upgrading from 0.5.0, start with fresh evidence in `.blitz/state`. The
first run rebuilds coverage. The new store retains valid historical passes and
clean manifests by default. See [Test state](guides/test_state.md) for storage
and retention.

If upgrading from 0.4.x, wrap even a single batch in a stage and expect grouped
results. Replace `run_stages/2` and `run_stages!/2` with `Blitz.run/2` and
`Blitz.run!/2`. Remove `parallelism`, `max_concurrency`, multipliers, overrides
and Blitz-specific `-j` flags. Specify workload estimates where defaults are
unsuitable. Ordinary workspace and Impact entry points default to fail-fast.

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
