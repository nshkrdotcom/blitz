# Test state

Blitz stores validation evidence, not build artifacts. A skip requires known,
complete current semantic inputs, a matching latest passed index, the required
materialization and no force or opt-out. Neither root Git cleanliness nor an
old successful pipeline can replace this check.

## One v2 authority

The default root is `.blitz/test_state_v2`. An explicit `store_dir` always
resolves to `<store_dir>/v2`, irrespective of existing files. V1 stores are never
read, migrated, deleted or used as fallback.

```text
.blitz/test_state_v2/
  indexes/by_task_state/sha256_<64 hex>.json
  publication_sequence.json
  .lease/owner.json
  results.ndjson                  # audit retention only
  commits/<commit>.ndjson          # audit retention only, if commit known
```

Only the structurally validated per-state JSON file authorizes coverage. Schema,
workspace/project/task/hash/command identity, types, status, reusable flag,
result ID and positive publication sequence must match. Missing, unreadable,
malformed, truncated or incompatible records are misses. A quoted fake status
inside output cannot authorize coverage. Hash path components are validated
before filesystem access. Standard Elixir JSON handles ANSI, Unicode, quotes and
all control characters; output tails with invalid UTF-8 are sanitized. Raw log
files remain byte-exact.

| Index status | Reusable? | Meaning |
| --- | --- | --- |
| `pending` | false | Known state revoked before an attempt; crash cannot preserve old pass |
| `passed` | true | Latest actual success with verified stable inputs/materialization |
| `failed` | false | Latest failed attempt defeats prior coverage |
| `unverified` | false | Success had changed/unknown inputs, was opted out, or scope was revoked |

A successful exit may be an audit `passed` record with `reusable: false`.
Skipped or blocked work is never recorded as a new successful execution.
Actual outcomes include separate child duration, queue wait, failure/admission
reason and bounded output. Environment values are hashed, never persisted raw.
Argv and output can still contain secrets; keep state and logs private.

## Identity and scope

Typed canonical SHA-256 hashes use the `blitz-test-state-v2` domain. Atom/string
keys, nil/false, tuple/list types and list ordering stay distinct. Unsupported
opaque terms do not become a hash via `inspect`. Inputs include:

- Project identity and owned current worktree files, effective config/lock and
  declared extra inputs, including ignored invalidators.
- Recursive local and external path dependency source/config/declaration/lock
  identity; all unresolved observations propagate uncertainty to dependents.
- Actual resolved executable, effective argv/cwd, last-wins explicit environment
  (including nil-unset), semantic task config, child toolchain and schema/library
  versions, plus declared consumer keys.

Resource priors, priority, host budgets, timeout, diagnostics, presentation,
output path, retention and store location are not semantic inputs. Changing only
these advisory settings does not invalidate an exact passing task.

Tracked and nonignored untracked files are inspected from each project's own
Git worktree with NUL-delimited names. Trees without a `.git` marker in the
project or its ancestors use a pruned filesystem traversal.
Nested project roots own their own files. Generated `.git`, `.blitz`, `_build`,
`deps` and `doc` trees and the configured store are excluded before traversal;
source `docs/` and `guides/` are retained. Explicit project/config/lock/invalidator
inputs are included even if ignored. Failed inspection is unknown, never empty.
Symlinks outside declared inputs and undeclared submodules cannot silently hide
inputs. File hashing streams bytes once into a shared category table per
snapshot, with best-effort before/after identity checks and one retry. Category
hashes project the same sorted, canonically encoded file entries without
repeating entry serialization or changing the v2 hash representation.

Dependency declarations are evaluated in a disposable paired Elixir VM through
supported direct Mix project APIs, in effective env/target. Task aliases,
application startup and runtime configuration are not invoked. A fixed script
receives its response filename through argv, loads the inspector's compiled
module when Elixir/OTP/ERTS match its build (otherwise compiles the same source
in the child), emits bounded normalized JSON, and validates lockfiles as literal
AST in the child. It does not evaluate lock
expressions or create dependency-name atoms in the parent. Unsupported wrappers,
unverified toolchain pairing, malformed locks and unmodeled dynamic values run
without reusable evidence. Trusted `mix.exs` code is still code, not a sandbox.
Locked external checkouts are assumed to correspond to their lock; editable
sources must be path dependencies or declared inputs.

Formatter/Credo configuration and explicit `--dot-formatter` files remain inputs
even when ignored. Supported literal formatter inputs/subdirectories and Credo
included/required selections are expanded freshly, so a newly created ignored
matching file changes identity. Traversal errors make inspection unknown.
Executable configuration or selections outside owned inputs make the affected
task opaque. Explicit formatter argv targets need known owned or declared inputs;
nonlocal or ambiguous mutation scope uses a conservative writer fence.

Unsetting `MIX_ENV` can leave Mix CLI task preferences ambiguous to the direct
inspector. That context, and an unresolved project CLI target preference, runs
without reusable evidence. Normal workspace construction supplies its explicit
task environment. Inspection never rewrites the actual command to establish a hit.

## Consumer keys and mutation

All task env functions/MFAs require a nonempty `cache_key`, even capture-free
functions. Every command mapper requires `command_mapper_cache_key`:

```elixir
test: [args: ["test"], mix_env: "test",
       env: &MyCI.test_env/1, cache_key: "test-env-contract-v3"]
```

```elixir
Blitz.MixWorkspace.Impact.run!(workspace, :test, [],
  command_mapper: &MyCI.wrap_validation/1,
  command_mapper_cache_key: "wrapper-and-input-contract-v2")
```

A key is the consumer's promise to cover callback code, captures, external inputs
and stable validation semantics. Changing the key changes identity. Unknown
custom tasks and aliases use all owned files and dependency inputs; they cannot
reuse without a key. A non-check formatter remains a writer regardless of key.
Inherited environment, databases, network state and arbitrary external reads are
not inferred. Declare them, force execution, or set `cache?: false`.

Cache eligibility and mutation scope are separate. An opted-out known read-only
validator invalidates its own project/task evidence. A known writer invalidates
its owned project scope; dependent evidence is checked against its current
transitive inputs, including unselected projects on their next invocation.
An opaque unkeyed environment callback, mapper or custom writer conservatively
invalidates the store and holds an internal mutation fence. Declare `read_only?: true`
when an unkeyed task and its callbacks do not mutate validation inputs; it
still cannot reuse evidence without the required semantic keys. Ordinary
independent read-only pipelines retain overlap.

At readiness, current inputs are checked and a known attempted key is marked
pending before execution. After child completion, a monitored resource-accounted
worker verifies inputs while same-ID and conflicting successors remain blocked.
Stable validators may publish the pre-execution key only when both observations
are known and equal. Changed/unknown inputs yield non-reusable audit success.
No post-pipeline rehash certifies untested state. Standard acquisition alone may
publish a verified post-lock/materialization key if declarations/config/env stay
stable. See [Impact CI](impact_ci.md).

Keep external inputs stable throughout a run. The checks detect ordinary edits;
they provide no filesystem snapshot isolation or arbitrary ABA/edit-and-revert
guarantee. Validation evidence does not promise generated build/PLT/docs files.
For an artifact producer, `required_outputs: ["_build/my-output"]` declares
project-relative regular files. Current content hashes participate in its exact
identity; missing or changed files cause execution. A successful producer must
actually materialize every declared file. Output-only changes may publish the
post-output identity when the validation inputs remained stable. Files must be
outside the task's tracked input surface (normally ignored generated outputs).
There is no artifact restoration, directory or glob contract. Use `cache?: false`
or bootstrap/force when outputs are not explicitly declared.

## Configuration observations

Live runs create a lightweight schedule and inspect configurations under the
same resource budget as other work. An invocation-local memo and local
`inspection/` records in the v2 store reuse normalized, guarded observations.
Structural validation of a normalized record is performed on admission to the
invocation-local memo; its current configuration and dependency guards are
checked again at every use. The records are replaceable and disposable;
deleting them causes reinspection, not loss of passing evidence. They contain
normalized Mix metadata and should not be uploaded as audit records. Unknown
or malformed observations miss the cache. Actual task inputs, dependencies, materialization and latest evidence
are still checked at readiness; actual execution is verified afterward.

Repository inventory is shared only within a dependency observation. A single
NUL-delimited Git query supplies tracked modes, index stages and untracked
paths. An absolute literal directory pathspec checks the project scope against
Git's effective worktree without a separate discovery subprocess. Caller-specific
ownership, exclusions and gitlink checks still apply. Regular-file content reads
can also be shared by a configuration guard and validation fingerprint within
that observation; category views and symlink authorization remain caller-specific.
Evaluating project code or retrying a snapshot discards both shared inventories
and content reads. Refinement after evaluation rereads the consumer's file
contents rather than trusting a previous stat signature, detects removed inputs,
and rechecks declared workspace invalidators. Task readiness and post-execution
verification each construct
a fresh observation. File contents and configuration guards are not replaced by
a clean-Git shortcut.

The isolated Mix inspector returns the selected dependency graph and the metadata
of its path projects in the consumer's actual dependency environment and argv.
It collects path metadata around Mix's dependency loading, not by launching
standalone Mix inspectors with synthetic dependency environments. Changed or
unavailable metadata fails closed. Validation hashes current files for each
selected path root and includes the selected graph in the closure identity.
This changes closure keys: older v2 evidence remains audit history but will not
match the new identities.

The resolved path closure is already flat: the parent computes each selected
path identity as a leaf of the consumer identity, without recursive graph
traversal or a second dependency-context memo. Conflicting contexts for one
canonical root still fail closed. The identity domain and digest structure
are unchanged by this simplification.

The isolated inspector resolves the graph in the same consumer project stack
entry used to read its metadata. A validated temporary lockfile is applied to
that entry without a second evaluation of the consumer project.

A standard live prerequisite checks the guarded resolved materialization graph
and current required paths, without constructing validation identities.
It cannot authorize a validation skip. The default guard reads the full root
input surface but does not construct unused validation category hashes. A
cached-only check under the explicit `inspection_inputs` contract observes
its declared configuration inputs directly, including current selections of
formatter child configs. It does not enumerate the Git validation inventory.
A miss falls back to the complete pre-inspection file observation before
executing Mix code. The declared input set is also checked before and after
fresh inspection, including ignored explicit inputs. A configuration guard
cannot certify validation or replace the full pre-inspection observation. Task
readiness and verification still observe the complete applicable dependency
closure independently. A guarded
configuration hit can use the first file snapshot when its input options already
match the resolved input surface; fresh project-code evaluation or a changed
input surface still requires refinement and stability checks. The full path
configuration guard and validation closure use one current file observation
with identical configured inputs and declared path scope. Validation projects
its category hashes from those entries without a second inventory traversal.
Only the configuration observation and guard digest are stored; the file
entries are local to one preparation or verification worker. A narrower
explicit configuration guard does not substitute for the full validation
fingerprint. The `project_observations` counter measures actual project file
observation attempts, including retries and refinements. The
`inspector_process_ms` counter sums elapsed bounded child execution times,
including process startup and supervision. Concurrent executions can overlap;
this sum is not an additional wall-time component.

By default, inspection reuse is keyed by the full current observed input surface,
exact argv/env, toolchain and dependency context. For conventional projects that
do not inspect arbitrary source/test files in `project/0` or config helpers,
`impact_policy: [inspection_inputs: []]` opts into a narrower configuration
contract. The direct guard includes `mix.exs`, `mix.lock`, `config`, the root
`.formatter.exs` and `.credo.exs`, the inspector's resolved configuration
paths, and currently selected formatter child configuration files. List all
additional files or directories read by configuration relative to each
inspected project, including any other nested formatter/Credo configuration
read by project code. Unlike the earlier projected guard, incidental nested
configuration files discovered only by the validation inventory are not
implicit inspection inputs. Workspace invalidators still apply. This
contract only narrows configuration inspection, never task fingerprints. The
list form applies to the entire inspected closure; only use it when the
contract is valid for all selected path projects, including external projects.
Prefer per-project declarations in mixed workspaces:

```elixir
impact_policy: [inspection_inputs: %{
  "apps/api" => [],
  "apps/worker" => ["priv/config_selection.exs"]
}]
```

Map keys are exact configured workspace project paths; values are additional
inputs relative to those projects. An empty list asserts that only the normal
configuration inputs are needed. Unlisted projects retain the default complete
input guard, including unlisted transitive and external path dependencies.
Project IDs resolve through the canonical workspace ownership map. Unknown
project IDs and invalid values are rejected before taking a store lease.
Do not opt in for dynamic configuration that reads undeclared inputs. Keep
external checkout contents consistent with their locks and explicit env contracts.

### Explicit inspector VM sizing

A separate VM is necessary for each distinct dynamic Mix context. When all
configuration evaluated in the entire inspected closure is invariant to the
BEAM scheduler configuration (including transitive and external projects), an
operator may explicitly choose `impact_policy: [inspection_schedulers: 2]`.
The positive integer requests that many total and online normal schedulers
using the paired Elixir launcher's `--erl +S n:n` option. It applies only to
inspection; actual commands retain their exact executable, argv and environment.
It is independent of `inspection_inputs`, does not change admission capacity
or reservations, and defaults to `nil` (no added VM flags). Do not use it if
project code reads or depends on scheduler count, dirty scheduler configuration,
VM arguments, or other runtime properties affected by the requested scheduler
configuration. The caller asserts equivalence; Blitz cannot prove it for
arbitrary project code. Incompatible inherited flags or a changed scheduler
count cause an unknown inspection rather than a guessed configuration. The
requested and verified profile is bound into observation and evidence identity;
no records from another profile authorize a skip.

## Leases, ordering and retention

Non-dry runs acquire an atomic local-filesystem `.lease` directory before
planning/reuse/execution and hold it through finalization/pruning. Contenders
retry for up to five seconds, then fail with a busy diagnostic. They cannot run
outside the lease. Owner tokens and worker capabilities guard publication;
canceled/dead workers cannot publish late evidence. Read-only plans never acquire
or create a lease; coverage while leased is unknown and always provisional.
This protects evidence integrity, not host scheduling or network filesystems.
An inventory scan under that lease enumerates every index path, reuses already
validated cached records, and reads unobserved records. Duplicate sequences
are checked across the entire inventory before retention or scope revocation.

A crash can leave a stale lease. **Never force-unlock automatically.** Inspect
its owner marker and verify that no process uses that exact v2 store. Only after
that verification remove that store's `.lease` directory. Use separate store
directories for independently concurrent runs. Do not remove another active
run's lock or any v1 state.

Index replacement uses a unique same-directory temporary file and atomic rename.
Audit append precedes terminal index publication. A persisted monotonically
increasing integer sequence is advanced before every publication, including
pending and revocation. Recovery scans validated indexes once when needed;
backward clocks and tied timestamps cannot change ordering. Duplicate sequence
records are invalid. Gaps after crashes are harmless. Atomic rename does not
claim power-loss transactional durability beyond the local OS/filesystem.

Compact retention keeps the latest eight distinct keys per workspace/project/task
by publication sequence, plus keys touched during the run until teardown.
Pruning runs once at teardown, not per decision. Compact mode creates no audit
stream, but preserves byte-for-byte any existing audit history when retention is
changed. Audit mode retains indexes/history; audit pruning does not delete it.
No NDJSON history scan can resurrect a failed/pruned exact record.

```sh
mix blitz.test_state.prune
mix blitz.test_state.prune --store-dir /tmp/blitz-state
```

Prune uses the same exclusive lease and v2 scope. See
[Migrating to 0.6.0](migration_0_6.md) for intentional format/API changes.
