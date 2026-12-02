# Test state

Blitz memoizes verified task outcomes, not build artifacts. Its compact default
store is `.blitz/state`; `--store-dir` selects another directory, relative to the workspace root unless absolute. The store uses
one fresh format. Older data is neither read nor migrated. Do not point a new
store at unrelated existing files. No environment variable selects retention,
store locations or scheduling policy.

```text
.blitz/state/
  .blitz-state            ownership marker
  lock/                   present while an Impact writer owns the store
  states/<digest>.json    latest outcome for that exact task identity
  baseline.json           latest verified clean-baseline entries
  manifests/<digest>.json verified clean-pipeline summary and state references
  results.ndjson          optional audit stream
  commits/<commit>.ndjson optional per-commit audit stream
```

Every exact digest has one authoritative state record. Passes are revoked
before a new attempt and written atomically after stable, successful validation.
Failed/unverified outcomes and missing or malformed records cannot authorize
reuse. A baseline or pipeline manifest references the same records; neither
can resurrect a revoked pass. Historical exact states remain available for
A-to-B-to-A reuse. Resource estimates are no longer semantic input identities.

Each non-dry Impact run takes the lock, including a run that skips all commands.
A competing writer gets an error immediately. An exclusive lock protects cooperating Impact writers and pruning. Other
processes may still mutate source files, and ordinary Blitz execution is not a
workspace-wide lock. If a process is forcibly terminated and leaves a lock,
remove it only after confirming the prior writer and any external work are no
longer active. The lock is intentionally not a PID-tracking or recovery service.

## Retention and pruning

Compact mode keeps exact outcome records without append streams. Audit mode
(`--retention audit`) adds complete outcome metadata, including captured
failure tails and optional per-commit logs. Compact invocation removes audit
artifacts in the owned store. Pruning keeps all valid passing exact states
and pipeline manifests by default, removes nonpassing/malformed records and
trims invalid baseline references. Finite limits keep the most recently
published states per project/task and manifests; unlimited retention skips
ordering and grouping work that is only needed for finite limits. Automatic pruning runs once after an invocation records work
(including recorded failures), a failed batch that may have revoked evidence,
or manifest publication. Exact warm reads do not scan the full store by
default. Within exclusive pruning, each candidate pass is read once; manifest
and baseline references are checked against the temporary set of surviving
valid passes. Ordinary coverage checks remain authoritative disk reads. Explicit limits apply even to a warm
invocation. Set `keep_per_task` and `keep_manifests` as Impact API options,
or `--keep-per-task` and `--keep-manifests` on the Impact CLI. Zero discards
the corresponding retained index. Set either limit to `:infinity` in the API
or `infinity` on the CLI to keep all valid history for that index. Manual
pruning is also available:

```sh
mix blitz.test_state.prune
mix blitz.test_state.prune --keep-per-task 16 --keep-manifests 32
mix blitz.test_state.prune --store-dir /tmp/blitz-state --retention audit
```

Audit pruning retains append logs; choose compact mode to remove them. Pass
retention is per project/task, not a global disk quota. Audit streams can grow
until explicitly compacted. To intentionally discard all evidence, remove the
owned store when no writer is active. Never remove an arbitrary consumer
directory as part of migration.

## Evidence identity and boundaries

Identity includes actual mapped argv, cwd, effective child environment (hashed,
not stored in plaintext), executable/toolchain observations, configured task
semantics, workspace invalidators, the task's source profile, discovered
transitive dependencies, lock/materialization state and declared inputs.
Implementation identity invalidates evidence when relevant observation code
changes. Standard asdf selection files are included; arbitrary custom wrappers
or tool installations may need explicit input declarations. The default
`env_inputs: :all` is conservative. Set an optional list of inherited variable
names or `{:except, names}` at workspace level or for a task to narrow that
part of identity under a caller-owned contract; explicit
child environment values/removals and conventional toolchain, loader and locale
variables remain included. This never changes the actual child environment.

Before/after observations detect observable changes, not all possible
change-and-restore races. Git-ignored conventional sources and discovered
custom input paths are observed; arbitrary additional or generated inputs
still need a truthful explicit contract. If exact inputs are unknown during
an actual attempt, revocation uses the same project, logical task, executable,
argv and canonical cwd family, including across equivalent explicit and
inherited environments. This may conservatively discard multiple passes of
that family; unrelated argv/project/task histories remain intact. Prerequisites and declared outputs must exist for skip and
publication. Output contents may have changed since a pass, and materialization checks are not a cryptographic package
provenance verifier. Keep normal Mix dependency acquisition configured and
use explicit inputs/outputs for nonconventional state. Unknown inputs prevent
reuse; they do not silently turn into an empty dependency list.
