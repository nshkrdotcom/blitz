# Test state

Blitz memoizes passed task outcomes, not build artifacts. The default compact
store lives under `.blitz/test_state_v1`; use `--store-dir` to select a different
location. No store or resource policy is selected by environment variables.

- `indexes/task_states.ndjson`: latest outcome per exact task-state hash.
- `baselines/current.json`: latest successful clean baseline.
- `manifests/<hash>.json`: passed clean-pipeline manifests for `run_many!`.

Exact passed states can skip repeated execution. Clean baselines can cover
unimpacted dirty-workspace task states; clean pipeline manifests can avoid
rebuilding project fingerprints on a matching clean invocation. A newer failed
result for the same state removes skip eligibility. `--force` bypasses reuse.
Dry-runs do not write the store.

Audit streams are optional (`--retention audit`) and include `results.ndjson`,
per-commit streams under `commits/`, and per-state indexes. Compact retention
prunes obsolete local records and keeps the current baseline. Manual cleanup:

```bash
mix blitz.test_state.prune
mix blitz.test_state.prune --store-dir /tmp/blitz-test-state
```

## Identity

Task-state hashes combine normalized workspace task/isolation declarations,
source invalidators, command executable, argv, cwd, environment hash, resource
estimates, project/task inputs, local dependency state, Elixir, OTP and Blitz
versions. Physical machine capacity is not a resource configuration field and
is not a replacement for the command's semantic input identity. Workloads whose
results depend on external mutable state should be forced or given explicit
fingerprinted inputs rather than relying on memoization.

The resolved lockfile participates in dependency-sensitive tasks. Local path
dependencies also require source fingerprints; a lockfile alone does not cover
those inputs. Unlocked Git dependencies do not produce reusable deterministic
coverage. Root workspace contract changes and the `.mix_workspace_ops/sources.tsv`
source overlay invalidate relevant workspace and pipeline state. The version
change to 0.5.0 invalidates prior task and pipeline hashes; no compatibility
reader or destructive cache migration is introduced.

## When results are written

Blitz persists outcomes for commands that actually ran, including failed
commands. Successful clean multi-task runs can update the clean baseline and
pipeline manifest. A failure blocks successful manifest creation. Blocked
commands have no new passed record. The compact state store is not an assurance
that dependency checkouts, compiled BEAMs, documentation or PLTs still exist.
Keep those bootstrap and cache policies in the consumer.
