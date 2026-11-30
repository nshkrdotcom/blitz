# Repository guidelines

- `Blitz.run/2` takes stages and returns input-ordered grouped actual results,
  including empty groups. Same-ID predecessors must succeed or be internally
  validated skips. Preserve independent-project read-only overlap, fail-fast
  active completion, process supervision, exact exit 124 versus deadline and
  bounded output. A skip/blocked command is not a fabricated successful Result.
- Skipping requires exact, known current evidence. Revoke old passes before
  an attempt, and keep failed or unverified outcomes from authorizing a skip.
  Verify inputs at readiness and after validation. Standard acquisition must
  verify the resulting lock and dependency materialization. Generated files
  count only when declared with `required_outputs`. Never restore artifacts.
- Keep canonical transitive and external dependency identity and explicit
  uncertainty. Isolate Mix configuration inspection from the parent VM and
  other invocations. Use the paired toolchain and keep configuration independent
  of task argv. Treat lockfiles as literal data and keep their atoms out of the
  parent. Dependency inspection must avoid running aliases, application config,
  or application startup.
- Opaque env callbacks/MFAs and command mappers require explicit semantic keys.
  Consumers declare repository-specific invalidators and external state. Keep
  cache eligibility separate from mutation scope: known read-only opt-out revokes
  its own scope; known writers revoke their owned scope and dependents check
  current closure; unknown writers fence safely. `read_only?` is not a cache key.
- Guard advisory configuration observations with conventional and declared
  inputs. Observations alone cannot authorize a skip. Start new reads after
  actual execution, and recheck readiness after a required acquisition.
  Prevent stale or canceled work from publishing evidence, and finalize evidence
  before releasing successors. Bound and clean up child processes, and keep
  resource accounting accurate through completion and cleanup.
- Resource estimates describe command demand. Respect explicit ceilings,
  observed headroom, and outstanding reservations. Keep waits and retries
  bounded under pressure or degraded telemetry. CPU elasticity is experimental
  and disabled by default. When enabled, it must respect explicit ceilings.
- Capture the effective inherited environment for invocation identity and
  inspection. Keep scheduling, dependency-source and test-state defaults
  independent of environment variables. Keep the parent environment intact.
- Execute the exact requested toolchain/argv. No hidden Mix-to-Elixir rewrite,
  `+S`, busy-wait flags, thread tuning or implicit global color configuration.
- Use deterministic fake providers/pure transitions and observable command gates
  for policy/concurrency regressions; no sleep-based overlap assertions. Keep
  real Mix integration and process cleanup tests alongside synthetic fixtures.
  Keep cases async unless they deliberately mutate parent VM-wide state; use
  the shared case-owned fixtures and isolation rules in `test/README.md`.
- Keep evidence publication atomic and exclusive to the active invocation.
  Dry-run must leave the store untouched and launch no inspector. Stale owner
  recovery requires manual verification.
- README, every guide, CLI/module docs, examples and changelog must match code.
  Keep historical version links, SVG/badges/license and zero third-party runtime
  dependencies. Do not claim unmeasured performance gains.
- Run targeted regressions while editing, then `bash scripts/ci.sh`: formatting,
  warnings-as-errors compilation and full tests, strict Credo, Dialyzer,
  warning-free ExDoc, actual examples and Hex content checks. Execute benchmarks
  per `guides/benchmarking.md`; distinguish synthetic policy from hardware data.
  Fix defects and rerun final gates. Report unavailable/unexecuted checks honestly.
- Do not commit, tag, push or publish unless the user explicitly authorizes it.
