# Repository guidelines

- `lib/` owns one resource scheduler and stage-plan execution contract. Do not
  add a flat executor, task-family worker caps, host multipliers, arbitrary
  public DAG/locks, cross-run host scheduling or legacy API adapters.
- `Blitz.run/2` takes stages and returns input-ordered grouped actual results,
  including empty groups. Same-ID predecessors must succeed or be internally
  validated skips. Preserve independent-project read-only overlap, fail-fast
  active completion, process supervision, exact exit 124 versus deadline and
  bounded output. A skip/blocked command is not a fabricated successful Result.
- V2 exact known current evidence is the only skip authority. Never restore a
  root-clean shortcut, manifest/baseline fallback or audit/NDJSON coverage scan.
  Pending revokes before attempts; failed/unverified outcomes defeat old passes.
  Verify inputs at readiness and after validation; never certify an untested
  post-pipeline tree. Standard acquisition alone has a verified post-lock and
  materialization contract. Generated files are not implied by evidence unless
  explicitly declared with `required_outputs`; never restore artifacts.
- Keep canonical transitive/external dependency identity and tagged uncertainty.
  Inspect deterministic trusted Mix config in a verified paired, run-owned child
  using direct Mix APIs and bounded, correlated JSON frames. The child resets
  request-local Mix state; configuration never depends on task argv.
  parse literal lock AST only in the child, without evaluation or parent atoms.
  Never run aliases/app config/runtime startup just to inspect dependencies.
- Opaque env callbacks/MFAs and command mappers require explicit semantic keys.
  Consumers declare repository-specific invalidators and external state. Keep
  cache eligibility separate from mutation scope: known read-only opt-out revokes
  its own scope; known writers revoke their owned scope and dependents check
  current closure; unknown writers fence safely. `read_only?` is not a cache key.
- Internal semantic conflict gates are input-oriented. Independent monitored
  preparation/verification workers share CPU/memory admission. Live runs do not
  eagerly construct an advisory plan. Configuration observations are advisory and require conventional plus declared
  input guards; no cached observation authorizes a skip. Share current facts
  by generation and enforce a new read-start boundary after actual execution.
  Serialize shared facts and inspector requests with invocation-owned monitored
  keyed handoff; never use distributed locks or polling for local contention.
  Yield only real missing acquisitions and reprepare after verification.
  Do not block the coordinator with snapshots, probes or store IO. Release command
  reservations on OS completion, retain inspector reservations until cleanup, finalize evidence before releasing successors,
  and prevent canceled/stale workers from publishing under the run's lease.
- Resource estimates describe command demand, not developer machines. Maintain
  mCPU, raw physical capacity, reserve-adjusted capacity, explicit ceilings,
  dynamic headroom baseline, outstanding full peaks and observation debits as
  separate values. Resource discovery exposes mCPU and tagged samples only;
  do not add flattened CPU/headroom aliases or treat an explicit ceiling as
  an observation. Keep bounded monotonic retries/degraded hold and one shared
  empty-active wait allowance. Pressure adds the strict live-headroom bound.
- CPU elasticity is implemented but experimental, opt-in and default false.
  Preserve scoped telemetry, two-window confirmation and 1.5x envelope; no
  launch bursts, explicit ceiling bypass or persisted learned history.
- Capture effective inherited environment for invocation identity. Only the
  isolated inspector changes request-local environment, restoring it afterward.
  No env-backed scheduling, dependency-source or test-state defaults. Never
  mutate the parent environment to size jobs.
- Execute the exact requested toolchain/argv. No hidden Mix-to-Elixir rewrite,
  `+S`, busy-wait flags, thread tuning or implicit global color configuration.
- Use deterministic fake providers/pure transitions and observable command gates
  for policy/concurrency regressions; no sleep-based overlap assertions. Keep
  real Mix integration and process cleanup tests alongside synthetic fixtures.
  Keep cases async unless they deliberately mutate parent VM-wide state; use
  the shared case-owned fixtures and isolation rules in `test/README.md`.
- Store writes require the exclusive v2 lease and valid worker capability.
  Structural JSON, atomic replacement, counter-before-publication ordering,
  latest-eight compact retention and audit preservation are correctness rules.
  Dry-run never writes, leases or launches an inspector. Stale lease recovery requires manual verification.
- README, every guide, CLI/module docs, examples and changelog must match code.
  Keep historical version links, SVG/badges/license and zero third-party runtime
  dependencies. Do not claim unmeasured performance gains.
- Run targeted regressions while editing, then `bash scripts/ci.sh`: formatting,
  warnings-as-errors compilation and full tests, strict Credo, Dialyzer,
  warning-free ExDoc, actual examples and Hex content checks. Execute benchmarks
  per `guides/benchmarking.md`; distinguish synthetic policy from hardware data.
  Fix defects and rerun final gates. Report unavailable/unexecuted checks honestly.
- Do not commit, tag, push or publish unless the user explicitly authorizes it.
