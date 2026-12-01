# Test state

The store is a local current-pass index, not a cache of build products or a
history database. Default path: `.blitz/evidence` beneath the workspace root.
`store_dir:` (or `--store-dir`) selects a dedicated, initially empty directory.
Blitz refuses to adopt arbitrary preexisting data. Existing stores from other
implementations are not migrated; choose a clean directory after validating the
location. Keep the store local, trusted and ignored by source control.

One invocation owns the store via an atomic lock-directory creation. A readable
owner marker contains the OS PID, BEAM PID and random ownership token. Concurrent
Impact owners fail rather than wait or silently take over. Each project/task has
one atomically renamed ASCII digest record, overwritten by a new successful
identity. No external terms are decoded. A malformed or missing record is a miss.
A writer fences all other Impact work and removes the current pass index. A real
validation revokes its own prior pass before observation and execution.

## Input identity and boundaries

The SHA-256 identity includes command id, executable, exact arguments, cwd,
effective inherited environment plus overrides, prerequisites, declared required
outputs, evidence key and mapper semantic key; the transitive declared local
project closure; workspace conventional configuration and extra paths; per-task
extra paths; executable bytes and conventional asdf selection files. Environment
values enter the digest only and are not stored as a plaintext inventory.

Project trees include untracked files and ordinary content, not just Git diffs.
The project-root generated entries `.git`, `.blitz`, `_build`, `deps`, and `doc`
are omitted from the implicit source tree. Nested known project roots are hashed
through the declared dependency closure, not accidentally through the parent.
The evidence store itself is excluded. Explicit input paths can include generated
and external state. Input files are streamed; file metadata and directory entries
are checked for observable mutation. Missing declared files, inaccessible files,
unsupported special files or internal symlinks prevent a reusable pass. Explicit
roots may resolve a symlink, and that resolved identity enters the hash.

Conventional workspace inputs: `mix.exs`, `mix.lock`, `config`, `.formatter.exs`,
`.credo.exs`, `.tool-versions` (presence or absence included). Tool discovery
hashes resolved executable files, the controlling BEAM's version and relevant
asdf selection files. It does not invoke a toolchain merely to identify it or
infer the target behind an arbitrary shim. You must declare opaque actual
installation state, remote dependency content, dynamically loaded files,
external services/data and other nonstandard semantics, or omit `evidence` and
always execute. No automatic arbitrary Mix dependency discovery, package-source
attestation or external database snapshot. Complete declared inputs are the
consumer's responsibility. Broad source hashing may conservatively invalidate
on changes that do not affect a particular task.

This contract assumes a trusted stable workspace and truthful, synchronous
read-only tasks. A command must finish its validation work before it exits.
It is not an adversarial filesystem snapshot, cannot detect all change-and-
restore races (including ABA within file timestamp granularity), and cannot
coordinate writes by unrelated processes. Required output checks establish
presence only. An ordinary workspace invocation does not read or revoke passes.
Do not use old evidence after an ordinary failed authoritative validation; use
Impact force or discard the pass index. Separate writable invocations are not
safe merely because they use different store directories.

## Recovery

After an abnormal owner death a lock can remain. Do not automatically remove it.
First establish that the owner, its external work, and any other writers
have stopped. Inspect the dedicated store and owner marker; discard the
entire `passes` directory, then remove `lock`. Re-run validation; never recover
or reuse possibly in-flight pass files. Temporary files, if left behind, are
ignored. Atomic rename is not a power-loss durability guarantee; there is no
fsync-based transaction log. After uncertain filesystem recovery discard all
passes. The format is private and has no compatibility or migration promise.
