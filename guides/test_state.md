# Test state

Suppose a test passed with version A of a file, then passed again after an edit
to version B. Impact keeps both passes by default. Restoring version A lets
Blitz reuse its pass once all observed inputs match and the prerequisites and
declared outputs exist. Build products must be restored separately. A declared
output directory can still exist after a file inside it has changed or
disappeared.

## What identifies a pass?

The state includes the project ID and task, mapped executable and arguments,
working directory, effective environment, toolchain observations, workspace
invalidators, task semantics and inputs. The input profile covers the relevant
source files, transitive dependencies and lock state. Before reusing the pass,
Blitz also checks dependency materialization and required paths. Resource
estimates are for scheduling and can change without invalidating a pass.

Blitz fingerprints the resolved executable and, for Mix, the Elixir and Erlang
executables. On Unix it also observes the shell used to launch the command.
It includes standard asdf selection and config files, the Elixir and OTP
versions and the identity of the code that observes inputs. Declare additional
inputs when a wrapper or custom tool installation depends on other files.
See [Impact CI](impact_ci.md) for the built-in profiles and their limits.

The default `env_inputs: :all` hashes the full effective child environment,
including overrides, before platform launch normalization. The evidence record
stores the hash. To exclude an inherited job ID that neither the command nor
its project configuration uses, set `env_inputs: {:except, ["CI_JOB_ID"]}`. To
select inherited variables by name, use a list such as
`env_inputs: ["DATABASE_URL"]`. A task setting takes precedence over the
workspace setting.

The child receives the same environment under either setting. Every explicit
child override or removal still participates. Blitz also retains toolchain,
loader and locale inputs such as `PATH`, `HOME`, `MIX_*`, `ERL_*`, `LD_*` and
`LC_*`. If a variable can change what the task does, keep it in scope.

Blitz revokes an existing exact pass before executing the command. When inputs
are unknown or the command cannot reuse evidence, Blitz revokes the passes for
that project ID, logical task, executable, argv and canonical working
directory. This can include passes with different environments. Other command
families retain their history. A failure or interruption leaves the revoked
pass unavailable. Before/after observations can catch a lasting input change
but can miss a change that was reversed during execution.

## The store on disk

The default directory is `.blitz/state`. Set `store_dir:` in the Impact API
or `--store-dir` on the CLI to choose a location. Relative paths resolve from
the workspace root. Use an empty directory or an existing 0.6.0 store.
Blitz refuses to adopt a nonempty directory without its ownership marker.
On upgrade, leave the old `.blitz/test_state_v1` data in place or discard it
separately. Version 0.6.0 starts fresh and has no migration step.

```text
.blitz/state/
  .blitz-state             ownership marker
  lock/                    exclusive writer lock
  states/<digest>.json     latest outcome for an exact task state
  baseline.json            clean baseline and its state references
  manifests/<digest>.json  clean pipeline summary and state references
  results.ndjson           audit mode only
  commits/<commit>.ndjson  audit mode, when a Git commit is available
```

Blitz writes compact records atomically. The record for an exact state is the
authority on whether it passed. A clean baseline explains a decision and a
manifest can speed up a clean pipeline check. Neither can authorize a skip if
the referenced pass is missing or invalid.

Each non-dry Impact invocation takes the lock, even if every command skips.
Pruning takes the same lock. A competing writer fails immediately. Ordinary
workspace runs and other processes can still change files while the store is
locked. If a killed process leaves a lock directory behind, confirm that its
writer and external work have stopped before removing it.

## Retention and pruning

Compact mode retains all valid historical passes and manifests by default.
Audit mode (`retention: :audit` or `--retention audit`) also appends full
outcome records, including execution metadata and bounded output tails. Log
files accumulate until a compact invocation or compact prune removes them.
Use audit mode consistently if you want to keep those logs.

Blitz prunes after it records work, publishes a manifest or detects a worker
failure that may have revoked evidence. It removes failed or malformed state
records, discards manifests with missing passes and trims invalid baseline
entries. While it holds the lock, it checks references against the passes
that survived the scan. Outside pruning, coverage checks read the pass on disk.
An unchanged warm run normally needs no full scan.

To bound compact history, pass `keep_per_task:` and/or `keep_manifests:` to
Impact. The first retains the most recently published passes for each
project/task pair. The second limits manifests across the store. Explicit
limits also trigger pruning on a warm run. Zero discards the corresponding
index. For unlimited history, use `:infinity` in the API or `infinity` on the
CLI. These limits count records and do not bound audit log size.

```sh
mix blitz.test_state.prune
mix blitz.test_state.prune --keep-per-task 16 --keep-manifests 32
mix blitz.test_state.prune --store-dir /tmp/blitz-state --retention audit
```

The Impact CLI accepts the same retention and history flags. Store location,
retention and scheduler settings use explicit options. To start over, remove
only the owned store after confirming it has no active writer.
