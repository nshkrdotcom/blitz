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
- Actual resolved executable, effective argv/cwd, effective inherited environment plus last-wins explicit overrides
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

Dependency declarations are evaluated through direct Mix project APIs in a
lazy paired Elixir child. The fixed bootstrap loads the compiled inspector on
a matching runtime or compiles the same source on a distinct verified runtime.
The parent and child exchange bounded versioned JSON frames with request IDs
and a runtime handshake. Project output is separate from the protocol. Lock
AST is parsed as literals only in the child; aliases, application callbacks and
runtime configuration are not invoked. Unverified toolchains and unknown
metadata cannot authorize reuse. Trusted configuration is not a sandbox.
Locked external checkouts must correspond to their lock; editable sources must
be path dependencies or declared inputs.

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

Live runs own a shared observation table and a lazy isolated inspector. Equal
configuration contexts reuse validated normalized metadata in that table or
in the v2 `inspection/` directory, subject to current configuration and path
closure guards. Metadata is disposable and never authorizes a task skip by
itself. Older observation keys cannot match this configuration contract.

Configuration is conventional by default: `mix.exs`, `mix.lock`, `config/`,
root `.formatter.exs` and `.credo.exs`, resolved configuration/lock paths and
selected formatter child files. Declare all additional configuration reads,
including ignored paths, per workspace project or canonical external path root:

```elixir
impact_policy: [extra_config_inputs: %{
  "apps/worker" => ["priv/config_selection.exs", "VERSION"],
  "/work/shared" => ["settings.json"]
}]
```

Values add inputs relative to the named project, or absolute declared inputs.
Unlisted projects use the same conventional model, including transitive path
projects. There is no global list or full-source configuration-guard fallback.
Workspace invalidators still apply. Validation independently covers actual
current owned source, test, configuration, lock and dependency inputs. A source
edit does not by itself invalidate configuration metadata. Reading undeclared
files or depending on task argv in project configuration is unsupported: move
such choices to explicit Mix.env/target or effective environment and declare
any additional reads. Actual executed task argv remains part of task identity.

The isolated service serializes one bounded outstanding request. Its launch
identity binds the paired executable, bootstrap and effective boot environment.
`MIX_ENV`, `MIX_TARGET`, `MIX_BUILD_PATH` and `MIX_DEPS_PATH` are request-local.
The child evaluates with empty `System.argv()`, restores request-local env and
code paths and stops Mix between requests. Project code must be deterministic,
request-local and must not leave processes, ETS, persistent terms, loaded apps,
NIFs, changed VM options or other hidden global state. This is not a universal
VM reset. Relative startup flags that change meaning with cwd are unsupported.
Timeouts, malformed or mismatched frames, runtime mismatch and detected reset
failures close the child; uncertainty cannot supply passing evidence. The
service retains its reservation through idle time and guardian cleanup and
can be recycled under pressure or a change of launch identity.

The consumer's resolved Mix graph supplies path-project metadata in the actual
scoped dependency context. Current canonical root facts are shared in the run
observation table; Git inventories, file contents and selected snapshots have
one mutation generation. Detected mutation, writer admission, fresh project
evaluation and retry advance the generation conservatively. A post-command
read-start boundary excludes facts that began before that command completed;
nested observations inherit the minimum. Independent read-only work can reuse
facts within a generation. External inputs, toolchain files and inherited env
must remain stable during the invocation except for scheduled and detectable
mutations. Exact evidence is published only after applicable current inputs
are verified. A generation is deliberately invocation-wide, so a mutation may
invalidate unrelated facts as well. No stat-only or clean-Git skip shortcut.

A requested task checks materialization at readiness using the same state as
its validation decision. A known missing prerequisite yields real acquisition
and the task is prepared again only after verification. Present prerequisites
have no command or result occurrence. Advisory plans use existing guarded
metadata only; a cache miss remains unknown, not an invented prerequisite or
passing result. They do not start an inspector or take a lease.

## Leases, ordering and retention

Non-dry runs acquire an atomic local-filesystem `.lease` directory before
planning/reuse/execution and hold it through finalization and any write-driven retention. Pure skips with
no index publication do not trigger a retention scan. Contenders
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
