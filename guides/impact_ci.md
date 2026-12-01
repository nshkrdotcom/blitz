# Impact CI

Impact CI automatically determines which project/task states need execution.
It uses the same resource scheduler as ordinary workspace runs. Verified skips
are resolved before command resource admission.

```bash
mix blitz.workspace.impact test
mix blitz.workspace.impact compile --dry-run
mix blitz.workspace.impact docs --base main --head HEAD
mix blitz.workspace.impact test --force
mix blitz.workspace.impact test --blitz-cpu 1.5 -- --seed 0
```

Conventional tasks need only their existing Mix args and optional environment
settings. Blitz discovers dependencies from Mix configuration, observes the
local path closure and the lock/materialization state, and applies built-in
input profiles. It does not require a second dependency graph. Literal Mix
project definitions are read without evaluating them. Dynamic configuration is
inspected in a fresh Elixir process with the command's effective environment;
ordinary workspace runs do not launch that inspector. Unknown discovery or
unreadable inputs prevent reuse, rather than implying no dependencies.

## Decisions and pipelines

`Blitz.MixWorkspace.Impact.run_many!/3` accepts ordered task families and
optional per-task options. The common `runner:` options belong to the whole
invocation. Tasks pipeline by project ID; independent IDs can overlap. Actual
writer stages (including acquisition and mutating formatting) form boundaries
between validation batches so subsequent decisions observe the resulting state.
They do not indiscriminately clear every project's historical passes.

```elixir
Blitz.MixWorkspace.Impact.run_many!(workspace, [
  {:deps_get, []},
  {:format, ["--check-formatted"]},
  {:compile, []},
  {:test, []},
  {:credo, ["--strict"]},
  {:dialyzer, []},
  {:docs, []}
], runner: [budget: [cpu: 2]])
```

The ready command's exact identity is checked before skipping. Before actual
execution its previous exact pass is revoked. A new pass requires a successful
exit, known matching before/after inputs, present dependency materialization,
and required outputs. Failed, interrupted, or unverifiable work cannot create
passing evidence. A prior exact historical state can be reused after returning
to that state. Clean baselines explain unimpacted coverage; a clean-pipeline
manifest can avoid scheduling when its current commands and authoritative
passes still match. It is not a Git-only bypass of current input checks.

Decisions are `:run`, `:skip` or `:force_run`. `coverage_source` identifies
exact state, clean baseline, changed-file impact, missing coverage, missing
inputs/outputs, preflight, forced work, or unverifiable semantics. Dry-runs
explain observations without executing configured tasks or writing evidence;
dynamic configuration inspection may still evaluate trusted project code in
its isolated child. Summaries retain selected/skipped/total counts and executed
results. `only_projects` and `command_mapper` remain available in API options.

## Input profiles

- `mix.exs`: project configuration and declarations.
- `mix.lock`: dependency-sensitive tasks. Acquisition uses declaration identity
  by default; `impact_policy: [deps_get_lockfile_self_invalidation: true]`
  opts into lockfile-sensitive acquisition evidence.
- Markdown, docs and guides: documentation tasks.
- Test files: format, test and Credo.
- Elixir source and configuration: relevant validation families.
- Dependency-sensitive tasks include transitive local dependency sources and
  resolved materialized dependency contents. Paths outside the configured
  workspace are also observed, not silently omitted.
- Formatter and Credo source profiles stay local; lock and materialized tooling
  inputs are included. Declare any custom imported/plugin source inputs not
  represented by the conventional profile.

Root workspace invalidators and source-selection overlays participate in the
identity. `impact_policy` supports `workspace_invalidators`,
`aggregate_docs_projects` and acquisition lockfile behavior. Base/head and
explicit changed files describe impact, but exact current evidence is the
skip authority, not the Git diff alone.

## Optional task contracts

Use these only for inputs and semantics beyond conventional defaults:

```elixir
test: [args: ["test"], mix_env: :test,
       inputs: ["integration/schema.sql"],
       required_outputs: ["_build/test/lib/my_app/ebin"]]
```

`requires` checks prerequisite paths at launch; `required_outputs` checks
presence before reuse and after success. Workspace-level `inputs` extend every
selected task. `evidence` supplies a semantic identity for an opaque task;
`read_only?: true` explicitly asserts reusable validation semantics, and
`read_only?: false` disables reuse and fences the writer. Unknown Mix aliases
and unknown Mix tasks execute unless their semantics are explicitly established.
An actual `mix format` writer never becomes a read-only check merely by adding
an evidence key. An explicit command mapper must truthfully represent the
configured task and its inputs. Mutable external services require a suitable
explicit input or forced execution.

Ordinary runs do not publish or revoke Impact evidence. Consumers should use
Impact for authoritative repeat validation. No evidence proves that an
arbitrary asynchronous command has completed unreported work. See
[Test state](test_state.md) for storage and [Resource scheduling](resource_scheduling.md)
for execution and cancellation limitations.
