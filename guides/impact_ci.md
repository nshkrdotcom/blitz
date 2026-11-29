# Impact CI

Impact selects exact current project/task states; the common resource scheduler
executes them. `plan/4` and dry-run are provisional. Live skips and publications
are reevaluated at readiness after predecessors and conflicting writers resolve.
Root cleanliness, a baseline or a previous pipeline never authorizes a skip.

```sh
mix blitz.workspace.impact test
mix blitz.workspace.impact --dry-run test --explain -- --seed 0
mix blitz.workspace.impact compile --base main --head HEAD
mix blitz.workspace.impact test --force --blitz-diagnostics summary
```

Impact accepts only one task and recognized switches before the first literal
`--`. Put child arguments after it; `--dry-rn`, `--forse` and extra positionals
fail before execution or store writes. Shared `--blitz-*` runner options may
precede or follow the task. Last occurrences win. Everything after `--`,
including later separators and reserved-looking flags, is passed unchanged.

## APIs and summaries

```elixir
Blitz.MixWorkspace.Impact.run_many!(workspace, [
  :deps_get,
  :format,
  :compile,
  {:test, ["--seed", "0"]},
  {:test, ["test/special_test.exs"], [only_projects: ["apps/api"]]},
  :credo,
  :dialyzer,
  :docs
], runner_opts: [fail_fast?: true, diagnostics: :summary])
```

`run!/2,3,4` returns one summary; `run_many!/2,3` returns one per supplied spec,
in input order, including a warm all-skip run. Specs are a task atom, `{task,args}`
or `{task,args,opts}`. `selected`, `skipped`, `total` describe actual occurrences;
`executed_results` contains actual record maps, never invented passes for skips
or blocked work. A real dynamically yielded acquisition is counted once in its dependent
spec; an unnecessary conditional slot is not an occurrence. Dry-run may add
`deferred` for conditional/provisional decisions. Failures persist actual
outcomes before raising aggregate `Blitz.Error`.

Outer options are `dry_run`, `force`, `only_projects`, `changed_files`, `base`,
`head`, `store_dir`, `retention`, `impact_policy`, `command_mapper`,
`command_mapper_cache_key`, `runner_opts` and `explain`. Unknown keys fail.
Per-spec overrides are limited to `force`, `only_projects`, `command_mapper` and
`command_mapper_cache_key`. Runner/store/retention/ref/change/policy settings are
run-wide. `runner_opts` accepts the exact `Blitz.run/2` options; impact defaults
`fail_fast?: true`, while an explicit false enables collect-all.

`only_projects` must name configured project IDs. It limits OS execution without
removing dependencies from fingerprints. `force` applies to selected real tasks
and defeats hits, but does not create an unnecessary fetch. `changed_files`
provides explanation, not proof of unchanged current bytes. Invalid explicit
Git refs disable reuse even when an older matching record exists. `base/head`
never replace worktree inspection. Dry-run never creates state, takes a write lease or starts an inspector.
`explain: true` prints decision reasons and requests runner trace unless a caller
explicitly set diagnostics.

Plans retain `workspace`, `store`, `task`, `stages`, `git`, `graph` and
`workspace_state_hash`. Decisions include command/task, task/project/command/env
hashes, `covered?`, `impacted?`, `decision`, `reason` and `coverage_source`.
Unknown hashes may be nil. Baseline fields and `fast_skipped?` are removed.

| Decision/source | Interpretation |
| --- | --- |
| `:skip` / `:exact_task_state` | Current complete identity has a valid latest pass and prerequisites |
| `:run` / `:impacted` | Changed relevant inputs have no exact pass |
| `:run` / `:missing_evidence` | No valid current exact record |
| `:run` / `:unknown_inputs` | Inspection cannot establish complete identity |
| `:run` / `:uncacheable` | Opt-out, mutator or missing custom/callback contract |
| `:run` / `:prerequisite` | Physical dependency scope is missing or uncertain |
| `:force_run` / `:force` | Explicit forced attempt |

## Input surfaces

All reusable built-ins include project identity, Mix/config, effective env, task
semantics, configured workspace invalidators and runtime/schema versions.

| Actual standard Mix task | Additional inputs and behavior |
| --- | --- |
| `deps.get` | Lock and recursive declaration/lock closure; verified acquisition scope/materialization, not path dependency source-only changes |
| `format --check-formatted` | Format files/config and dependency closure for imported plugins; supported extra paths/flags allowed, migration or ambiguous writing options disallow reuse |
| Writing `format` | Always runs; tracked-input writer, never a validator |
| `compile` | Source/config/priv, lock, dependency closure and unclassified files |
| `test` | Compile surface plus tests, fixtures and support |
| `credo` | Source, tests, Credo config, lock/closure and unclassified files |
| `dialyzer` | Source/config/lock/closure and unclassified files; PLT not guaranteed |
| `docs` | Source/docs/config/lock/closure, declared aggregate inputs and unclassified files |
| Custom/alias | Complete owned files and closure; requires explicit stable-validation key |

Markdown/docs-only changes preserve unrelated non-doc states under the standard
surface assumption. Tests reading Markdown should declare it as an invalidator
or run without reuse. Unknown/unclassified fixtures remain conservative inputs.
Actual executable/argv and project aliases determine classification, not a
friendly configured task name. Alias functions are not executed as probes.

Recursive path graphs include transitive and external sibling roots and their
locks/config. Editing C in A→B→C changes dependency-sensitive A/B keys. A sibling
repository is inspected even if the workspace root is clean. Cycles, unresolved
roots, failed Git/file/Mix inspection, malformed locks and unlocked remote
identities propagate unknown; independent known subgraphs remain usable.

Root `mix.exs` is generic policy. Repository-specific overlays are explicit:

```elixir
opts = [impact_policy: [workspace_invalidators: [
  ".mix_workspace_ops/sources.tsv",
  "build_support/dependency_resolver.exs",
  "build_support/workspace_contract.exs"
]], runner_opts: [diagnostics: :summary]]
Blitz.MixWorkspace.Impact.run_many!(workspace, [:compile, :test], opts)
```

These paths are examples, not defaults. Invalidators apply to custom specs too.
`aggregate_docs_projects: ["."]` additionally includes workspace docs inputs for
a declared aggregate docs producer.

## Ready-boundary verification and overlap

The live scheduler retains only requested task occurrences without constructing
an advisory plan. At readiness, a missing prerequisite yields a real acquisition;
verified success reprepares the dependent occurrence. A validated skip releases same-ID
successors without creating a `Result`. Independent monitored preparation and
finalization workers perform snapshots and isolated Mix inspection under the
same CPU/memory policy; store publication is serialized by the lease owner.
Configuration observations and current facts may be reused with their guards
(see Test state). Child completions, owner shutdown, deadlines, heartbeats
and fail-fast remain responsive while that work runs. Actual OS completion
releases the child's reservations; logical successors wait until evidence is
finalized. Finalization has priority over new preparation.

A known attempted state is marked pending before launch. Stable read-only
validation publishes the **pre** key only after known equal before/after inputs.
Input changes or uncertainty produce an actual non-reusable result. A forced
failure defeats any earlier pass; no baseline escape exists. `cache?: false`
invalidates the known read-only task's own scope without unnecessarily revoking
unrelated evidence. Unknown-scope callbacks and custom writers conservatively
fence/invalidate all affected work. Known scoped writers revoke their owned project scope; dependent tasks must
establish their current closure before reusing evidence. Unrelated and unchanged
unselected scopes need not be erased. `read_only?: true` on an unkeyed task
asserts read-only inputs without granting a reusable result. See [Test state](test_state.md) for keys and leases.

Internal input-oriented conflicts order related readers/writers: an earlier
formatter or acquisition must finish before a dependent reader is skipped or
certified; earlier readers resolve before later conflicting writers. Known
disjoint writers can overlap. Ordinary independent read-only pipelines have no
workspace-wide stage barrier. Consumers still own artifact/database/port
isolation. This is not a public arbitrary DAG or shared-lock API.

## Dependency acquisition and conditional preflight

Artifact scope comes from the actual project/cwd, effective Mix env/target,
explicit `MIX_DEPS_PATH` or inspected deps path, actual lockfile and declarations,
and acquisition argv. `deps.get --only test` is distinct from `--only prod`.
Applicable dependencies include resolved transitive `only:`/`targets:` and
optional/override semantics; unrelated lock entries do not imply checkouts.
Path deps must exist at their declared paths rather than under `deps`.

Missing required remote lock/checkouts triggers preflight if enabled. A no-dep
project does not need an empty deps directory or a configured `:deps_get` task.
Unknown applicability cannot authorize a skip or fabricate a missing-artifact
failure. If scope cannot be determined, execute without reusable evidence and
report bootstrap uncertainty; callers own custom-command bootstrapping.

Implicit acquisition uses configured `:deps_get` argv/env with the dependent's
effective scope. Conflicting explicit env/path or known `--only` restrictions
raise an actionable configuration error. `preflight?: false` disables implicit
bootstrap, not explicit acquisition's evidence/materialization checks. A required
preflight cannot skip because of an old pass. After success, unknown or still-missing
required artifacts are a prerequisite failure and block the chain.

Conditional slots check readiness, so an earlier explicit fetch or equivalent
synthetic fetch avoids duplicate work only while prerequisites remain present.
Different environments, targets, paths, lock/declaration state or restrictions
are distinct. Later deletion triggers another fetch. User-requested explicit
task occurrences are never deduplicated, and no retry loop repeatedly fetches an
unsatisfied prerequisite.

Standard acquisition may publish a **post-acquisition** key after exit zero if
declarations/config/env stayed stable, lock/current closure are known and all
applicable required artifacts exist. Lock changes are legitimate only for this
narrow contract. Custom aliases/mappers cannot silently inherit it. Writing
formatters and arbitrary mutators never certify a new post-tree as validated.

Build BEAMs, PLTs and docs outputs are not guaranteed by validation evidence.
For specific generated regular files, declare `required_outputs` on the producer;
Blitz checks their current content and requires successful materialization.
For undeclared artifacts needed by `--no-compile`/`--no-deps-check`, use
`cache?: false`, force or non-impact bootstrap. Always provision the artifacts
those flags require. Real examples and benchmarks exercise actual Mix projects;
a no-op mapper is only a storage/ordering fixture, not proof of Mix correctness.
