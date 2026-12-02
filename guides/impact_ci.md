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
project definitions, including supported data-only helpers and attributes,
are read without evaluating them. Dynamic configuration is inspected in a
fresh Elixir process with the command's effective environment and task
arguments. Ordinary workspace planning uses literal configuration and
filesystem checks by default, and never uses Impact evidence. Set
`preflight?: :inspect` on a task to request isolated dynamic ordinary
preflight. Initial
planning shares one monotonic discovery budget across selected projects and
tasks, including dry-run or clean-manifest verification. Each readiness
observation has its own budget across the dependency closure. Each budget
is up to 15 seconds, or the shorter finite runner `timeout`. Child output consumption and the JSON response size are limited
(1 MiB and 8 MiB respectively). On failure, excess output or timeout, discovery
is unknown, never an empty dependency list. The parent closes the port and
its child-local watchdog halts normal BEAM code; this is not containment of
arbitrary native code or detached children. The inspection budget is not an
end-to-end pipeline or filesystem-I/O deadline. Dynamic acquisition uses
the actual lockfile, dependency directory, active declarations and path closure.
Only confirmed missing materialization schedules automatic acquisition.
Unknown discovery prevents evidence reuse and automatic acquisition. Use
the umbrella child project paths for reusable evidence. Alternate project
files selected with `MIX_EXS` and Mix CLI environment or target selection
that cannot be established from the command remain unknown. Workspace tasks
set `MIX_ENV` by default, and task environments can set `MIX_TARGET` explicitly.
Explicit `mix deps.get` evidence checks the dependencies selected by
`--only` and `--target`, which default to all environments and targets.
Ordinary planning retains the fixed-path lockfile/bootstrap
heuristic without evaluating dynamic dependency helpers, including fixed
paths exposed through literal attributes and data-only helpers. Nonconventional
ordinary configuration may need inspected preflight or an explicit acquisition
task. An unconfigured acquisition task defaults to `mix deps.get`. Preflight
checks use the mapped target's cwd and effective environment. Each original
command is mapped once; automatic acquisition then shares the target's mapped
ID, cwd and explicit environment, retaining acquisition-only keys. Impact plans preflight before execution. An existing
planned acquisition is rechecked at readiness. Unknown state omits automatic acquisition even in a
forced run. Known materialized state skips acquisition unless explicitly
forced. Explicitly configured acquisition tasks can still run or be forced.
Plan acquisition explicitly after a pipeline task that can introduce a new
dependency or remove an existing checkout.

## Decisions and pipelines

`Blitz.MixWorkspace.Impact.run_many!/3` accepts ordered task families and
optional per-task options. The common `runner:` options belong to the whole
invocation. Validation tasks pipeline by project ID; independent IDs can
overlap. Stage classification and evidence eligibility use the same actual
command semantics. Conventional acquisition forms its own batch, with distinct
projects eligible to overlap. Unknown tasks, overridden aliases, mutating
formatting and other opaque writers are fenced and serialized rather than
allowed to overlap unrelated validations or each other. Project alias keys
are checked without launching an extra inspection VM. A stage with uncertain
semantics is a boundary between pipelined stages; compatible candidates
within it can still overlap. Following a writer, later groups are classified
again. If actual discovery reveals a different scheduling classification,
Blitz releases the unused reservation, drains active workers, observes again
and retries the command exclusively. The command has not executed and its
evidence has not been changed by the deferred attempt. Genuine opaque writers
remain exclusive. When inputs are unknown at launch, Blitz revokes passes
for the same project, task and command identity. Other command identities
keep their historical passes.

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

The ready command's exact identity is checked before skipping. A dirty
observation can be handed directly to an immediately admitted worker; if
admission is delayed, it is discarded and the worker observes again before
execution. There is no retained observation cache. Before actual execution its
previous exact pass is revoked. A new pass requires a successful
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
its isolated child. Dry-run summaries contain `selected`, `skipped` and `total`. After execution,
`executed_results` contains persisted result records, including task-state
identity, status, result ID and execution metadata. The compact on-disk index
may keep only the fields needed for evidence. `only_projects` and
`command_mapper` remain available in API options.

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
- Conventional compiler, test and configuration trees include ignored files
  that Mix can consume. Discovered nondefault source/test/config paths and
  docs extras extend the relevant profiles. Additional imports outside those
  paths and arbitrary task-specific scripts still need explicit inputs.
- Literal formatter globs and data-only Credo selectors extend their profiles;
  configured tooling can include path-dependency code. Unresolved dynamic
  selectors, alternate config flags and formatter subdirectories do not prove
  reusable evidence. Declare additional external custom check/plugin inputs.
- Reachable pinned Git Mix packages use literal declaration and checkout
  checks, including their transitive locked children. A proven missing or
  wrong pin can trigger acquisition; dirty, unsupported or unresolved closure
  cannot prove materialization. This is not a universal SCM validity verifier.

Root workspace invalidators and source-selection overlays participate in the
identity. `impact_policy` supports `workspace_invalidators`,
`aggregate_docs_projects` and acquisition lockfile behavior. Base/head and
explicit changed files describe impact, but exact current evidence is the
skip authority, not the Git diff alone. Git diff paths are workspace-relative;
ignored nested projects cannot inherit a clean-manifest hint from an enclosing
repository that does not represent them. A tracked nested scope still works.
The parent profile excludes subtrees containing their own `mix.exs`. Mix can
still load tests there. In 0.6.0 a changed nested test can be skipped unless
you declare its directory in the parent task’s `inputs` (for example,
`inputs: ["test/example/test"]`) or force execution.

A real manifest mismatch can require a new ready observation; terminal proof
remains independent.

Impact stops at a failed batch boundary even when nested runner `fail_fast?`
is false; false permits independent commands inside that batch. Distinct
mapped IDs sharing a writable cwd/build/deps location must still be safe to
overlap. The store lock is cooperative, not workspace-wide process isolation.
Inspected dry-runs execute trusted project configuration in a child and may
therefore have project-code side effects; they do not execute planned tasks.

## Optional task contracts

Use these only for inputs and semantics beyond conventional defaults:

```elixir
test: [args: ["test"], mix_env: :test,
       inputs: ["integration/schema.sql"],
       required_outputs: ["_build/test/lib/my_app/ebin"]]
```

`requires` checks prerequisite paths at launch; `required_outputs` checks
presence before reuse and after success. Output contents are not hashed or
restored. List the files the next stage needs when directory presence alone
is insufficient. Workspace-level `inputs` extend every
selected task. `evidence` supplies a semantic identity for a task; it is not an assertion
that the task is nonmutating. `read_only?: true` explicitly asserts validation
semantics for custom tasks, aliases or opaque mapped commands;
`read_only?: false` disables reuse and fences the writer. An actual mutating
`mix format` is always a writer, including conflicting check-only flags.
Conventional Mix task profiles are determined from the actual command, not
just the workspace task name. A non-Mix mapper requires a truthful read-only
contract to use the configured input profile. Custom task code, wrappers,
plugins and mutable external services require appropriate additional inputs
or forced execution.

By default the entire effective child environment is hashed. If a consumer
can establish which inherited variables affect its validation, it may narrow
that identity explicitly, for example `env_inputs: ["DATABASE_URL"]` or
`env_inputs: {:except, ["CI_JOB_ID"]}`. Configure a scope once at workspace
level or override it for individual tasks. Explicit
child overrides/removals and conventional toolchain, loader and locale
variables remain included. The actual child environment is unchanged. Do not
omit inherited variables that dynamic configuration or commands may read.

Ordinary runs do not publish or revoke Impact evidence. Consumers should use
Impact for authoritative repeat validation. No evidence proves that an
arbitrary asynchronous command has completed unreported work. See
[Test state](test_state.md) for storage and [Resource scheduling](resource_scheduling.md)
for execution and cancellation limitations.
