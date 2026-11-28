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
Git worktree with NUL-delimited names. Nonrepositories use a pruned traversal.
Nested project roots own their own files. Generated `.git`, `.blitz`, `_build`,
`deps` and `doc` trees and the configured store are excluded before traversal;
source `docs/` and `guides/` are retained. Explicit project/config/lock/invalidator
inputs are included even if ignored. Failed inspection is unknown, never empty.
Symlinks outside declared inputs and undeclared submodules cannot silently hide
inputs. File hashing streams bytes once into a shared category table per
snapshot, with best-effort before/after identity checks and one retry.

Dependency declarations are evaluated in a disposable paired Elixir VM through
supported direct Mix project APIs, in effective env/target. Task aliases,
application startup and runtime configuration are not invoked. A fixed script
receives its response filename through argv, emits bounded normalized JSON,
and validates lockfiles as literal AST in the child. It does not evaluate lock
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
affected project/dependent scopes. Configured but unselected projects whose
closures were not established in the invocation are potential dependents, so a
writer also revokes their project scopes. An opaque unkeyed environment callback,
mapper or custom writer conservatively invalidates the store and holds an
internal mutation fence. Ordinary independent read-only pipelines retain overlap.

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
Use `cache?: false` on an artifact producer or bootstrap/force it when needed.

## Leases, ordering and retention

Non-dry runs acquire an atomic local-filesystem `.lease` directory before
planning/reuse/execution and hold it through finalization/pruning. Contenders
retry for up to five seconds, then fail with a busy diagnostic. They cannot run
outside the lease. Owner tokens and worker capabilities guard publication;
canceled/dead workers cannot publish late evidence. Read-only plans never acquire
or create a lease; coverage while leased is unknown and always provisional.
This protects evidence integrity, not host scheduling or network filesystems.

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
