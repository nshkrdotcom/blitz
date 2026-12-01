# Impact CI

Impact is opt-in exact-current-pass reuse, not changed-file inference or a
baseline comparison. A missing or unverifiable input contract means execute.
There is no child configuration evaluation, hidden Mix command or inspector VM.

```text
ordinary workspace: plan actual commands -> shared scheduler

Impact: own store -> plan actual commands -> ready decision
                                            | exact pass: skip
                                            | otherwise: admit real command
                                            v
                       revoke -> observe -> run -> verify -> publish if safe
```

The decision is made only when the same-ID predecessor is finished. Cold misses
avoid hashing solely to establish a miss. A warm pass requires one matching
filesystem observation and present required paths/outputs; it does not reserve a
command worker's resources. A real read-only attempt revokes first, observes
before and after, and publishes only after success with matching known inputs
and present required outputs. A dirty old pass may require a decision observation
plus two execution observations. No shared observation cache hides this cost.

## Declare what validation means

- `dependencies`: map from workspace-relative or absolute project roots to all
  their direct local path dependencies, including external roots and leaves.
  Use `[]` for a known leaf. Missing reachable declarations are unknown. This
  graph governs input hashing, not execution ordering.
- `inputs`: workspace-wide paths relative to the controlling root; per-task
  `inputs` relative to each child project. Include relevant external config,
  generated/materialized state, actual toolchain identity, and other nonstandard
  inputs. The lockfile is hashed as data, never executed.
- `evidence`: nonempty task semantic key, asserting a complete read-only input
  contract. Change it when validation semantics or opaque state changes. A key is
  not an automatic proof that the assertion is true.
- `required_outputs`: project-relative or absolute regular files/directories
  that must be present at skip and publication. This is an existence check, not
  output-byte verification. Declare content separately when relevant.
- `requires`: prerequisite paths checked by the real runner before each launch,
  and during evidence observation. Existence alone is not authenticity.

For a task with `acquire: :deps_get`, acquisition is an actual writer stage on
all selected projects, and evidence is revoked before that stage. Separate
acquisition from repeat validation to use warm evidence. Do not declare a writer
as read-only; common direct Mix writers are recognized even if declared read-only.
Custom tasks and mappers require truthful consumer assertions. Read-only tasks may
write their own isolated generated outputs, but must not mutate another task's
validation inputs. Use writer fences otherwise. Outside writers and concurrent
ordinary runs are not coordinated with Impact.

```elixir
alias Blitz.MixWorkspace.Impact

summary = Impact.run!(workspace, :test, ["--seed", "0"],
  runner: [budget: [cpu: 4]], explain: true)

summary.executed_results
summary.skipped

Impact.run_many!(workspace, [:format, {:test, ["--seed", "0"]}])
```

A summary has `task`, `stages`, `executed_results`, `skipped`, and `planned`.
Stage outcomes contain actual `Blitz.Result` structs or explicit skip/plan
records. No fabricated successful execution is returned for skips. Errors raise
`Blitz.Error`; independent active work may already have completed. `force: true`
requests actual execution; fail-fast may leave later work unattempted. Only
attempts are authoritative for revocation. `dry_run: true` never creates a store
or runs commands. Its answer is advisory, and steps after a writer are planned
to run rather than trusting old evidence. `only_projects` filters by configured
project IDs. A `command_mapper` must preserve project id and cwd; provide a
`semantic_key` covering opaque behavior or it is treated as a writer.

CLI: `mix blitz.workspace.impact TASK [--force|-f] [--dry-run] [--explain]
[--store-dir DIR] [Blitz runner options] -- [child arguments]`.
