# Blitz

<p align="center"><img src="assets/blitz.svg" alt="Blitz logo" width="200" /></p>

Resource-aware local command execution for Elixir tooling. One static stage
scheduler handles raw commands and Mix workspaces. Impact optionally reuses a
successful validation when its explicitly declared input contract still matches.

Blitz does not evaluate child Mix configuration in its own VM, discover arbitrary
Mix dependency graphs, or launch inspectors. It is not a build cache, distributed
scheduler, sandbox or package manager.

## Requirements

Elixir 1.18 or later and compatible Erlang/OTP. Mix builds Blitz's runtime
dependency, erlexec, with Make and a C++ compiler. erlexec supports Linux,
macOS and several other Unix platforms. Its native manager requires a nonempty
`SHELL` in the application environment even for direct argv execution.

For tooling-only usage declare Blitz with `runtime: false`. For development
against an unreleased checkout, use a local path dependency.

## Run commands

```elixir
stages = [
  %{commands: [
    Blitz.command(id: "core", command: "mix", args: ["compile"], cd: "apps/core"),
    Blitz.command(id: "web", command: "mix", args: ["compile"], cd: "apps/web")
  ]},
  %{commands: [
    Blitz.command(id: "core", command: "mix", args: ["test"], cd: "apps/core"),
    Blitz.command(id: "web", command: "mix", args: ["test"], cd: "apps/web")
  ]}
]

Blitz.run!(stages, budget: [cpu: 4, memory_mib: 4096])
```

IDs are unique within a stage; successive commands of one ID are ordered, and
unrelated IDs can overlap. Results are grouped in input-stage order. A failed
command blocks its ID's successors. `fail_fast?: true` stops new work and drains
already admitted commands. `Blitz.run/2` returns `{:ok, groups}` or
`{:error, error, groups}`; `run!/2` raises on failure.

Commands accept explicit `resources: [cpu: 1.5, memory_mib: 512, priority: 0]`,
`env` overrides (`nil` unsets), `requires` paths and `output_path`. Resource
estimates are advisory, not kernel isolation. Budgets only lower detected
capacity. Output tails retain at most 50 bounded lines; optional output files
retain combined stdout/stderr bytes. See [resource scheduling](guides/resource_scheduling.md).

## Ordinary workspace

In the controlling Mix project's `project/0` keyword list, configure e.g.:

```elixir
blitz_workspace: [
  projects: ["apps/*"],
  dependencies: %{"apps/core" => [], "apps/web" => ["apps/core"]},
  tasks: [
    acquire: [args: ["deps.get"], mix_env: :test],
    test: [args: ["test"], mix_env: :test, acquire: :acquire],
    format: [args: ["format", "--check-formatted"], read_only?: true]
  ]
]
```

```sh
mix blitz.workspace test -- --seed 0
mix blitz.workspace format --blitz-cpu 2
```

`acquire` is optional and always runs as a real command for each selected
project. A `requires` list can assert materialized paths at launch. For more
specific prerequisite checks use a real acquisition/validation task. No
implicit dependency fetching, guessing from `deps/`, or evidence processing
occurs on the ordinary execution path.

The `dependencies` map is used only for Impact observations; it does not impose
cross-project execution ordering. Choose a task order consistent with project
writes, or use separate invocations where a global barrier is required.

## Impact: explicit exact-pass reuse

Configure a read-only validation with a nonempty semantic key, and declare the
complete reachable graph, including every leaf. For example, a dependency-free
local project with an explicitly identified toolchain:

```elixir
blitz_workspace: [
  projects: ["apps/core"],
  dependencies: %{"apps/core" => []},
  inputs: [".tool-versions"],
  tasks: [
    test: [args: ["test", "--seed", "0"], mix_env: :test,
           evidence: "unit tests; pinned native toolchain and fixtures"]
  ]
]
```

The key is a consumer assertion that the declared task, graph and inputs cover
all meaningfully mutable validation state. The toolchain must really be pinned;
include actual resolved toolchain files or a trustworthy semantic identity when
shim or installation state is not captured by the conventional selection files.
For external path dependencies declare their roots and their own outgoing edges.
For Hex/Git materialization, declare the actual required paths and materialized
input trees or an independently verified immutable source identity. A lockfile
by itself is not proof of the contents of a checkout.

```sh
mix blitz.workspace.impact test --explain
mix blitz.workspace.impact test --dry-run
mix blitz.workspace.impact test --force
```

The first successful, stable run can publish a current pass; subsequent exact
matches skip. Unknown observations execute without publishing. Missing required
outputs force execution. Impact writers revoke all passes before execution.
Read-only tasks without a key execute without reusable evidence. If acquisition
is configured for the validation, it is a writer fence and there is no warm-skip
benefit across that acquisition. Run acquisition separately when a sound
materialization contract can be established.

Only Impact attempts own and revoke evidence. An ordinary run is not an
assertion of evidence freshness; clear evidence or use Impact for authoritative
validation attempts. No baseline manifests, history, migration, or automatic
stale-lock takeover. Do not share a writable workspace with other invocations
or outside writers while relying on a pass.

See [Impact CI](guides/impact_ci.md), [test state](guides/test_state.md),
[downstream integration](guides/downstream_integration.md), and
[benchmarking](guides/benchmarking.md) for the full contract and qualification.
