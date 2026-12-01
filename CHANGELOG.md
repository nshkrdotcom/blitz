# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.6.0] - 2026-11-30

### Added

- Preserve automatic Mix dependency discovery and acquisition, task-specific
  input profiles, historical passing states, clean baselines, pipeline summaries,
  audit retention, pruning, deadlines and progress reporting on the released
  feature foundation.
- Support fractional CPU quotas and demands, task-specific resource estimates,
  explicit memory ceilings and bounded waits for transient memory pressure.
- Add shared CLI parsing for runner options, including fractional CPU budgets,
  execution deadlines and memory wait deadlines, with exact child argument
  passthrough. Retain Impact base/head, explanation, force and retention controls.
- Support explicit prerequisite paths, additional evidence inputs, semantic
  identities, required outputs and optional inherited-environment input scopes
  as extensions to automatic discovery.
- Add native comparative benchmark tooling and focused regression coverage.

### Changed

- Keep a single static stage scheduler; skip verified commands before resource
  admission. Hand immediate dirty observations to the admitted worker, discard
  observations across admission waits, and stop manifest verification at the
  first mismatch. Safely drain active work and retry newly discovered writers
  exclusively before launch, keeping predecessor ordering and grouped results.
  Ordinary workspace execution does not use Impact evidence.
- Separate subprocess execution from scheduling. Resolve the executable against
  the child's working directory and effective PATH, preserve exact argv,
  pass environment overrides and removals to the port, retain bounded output
  tails and complete optional logs,
  and preserve the progress heartbeat. Use child-local ANSI configuration
  rather than rewriting Mix invocations.
- Retain conditional GNU timeout/kill support for finite deadlines and group
  cancellation on supported hosts; ordinary execution works with OTP ports
  when those tools are absent. No third-party runtime dependency or native
  compilation requirement is introduced.
- Discover conventional literal Mix dependencies without evaluating project code
  in the coordinator, including data-only helpers and common literal attributes.
  Default ordinary planning to literal and filesystem preflight, including the
  fixed-path bootstrap case. Evaluate dynamic configuration in a fresh child
  for Impact or explicitly inspected ordinary preflight. Share one initial
  discovery deadline across selected projects and tasks; separately bound
  readiness observations, output and response size. Use active declarations,
  actual dependency paths and transitive requirements when known. Unknown
  discovery neither authorizes acquisition nor establishes passing evidence.
  Recheck planned acquisition at readiness; use mapped target context.
  Map original commands once each, align automatic acquisition with the mapped
  validation, and allow unique mapped IDs without treating them as paths.
- Read project source bytes once per observation and share content digests
  across task profiles. Deduplicate package-closure traversal within each
  observation and nested-project boundary checks within each file scan.
  Use deterministic term hashing and OTP crypto.
- Revoke exact passing evidence before execution and publish only after a
  successful command with stable, known inputs and present prerequisites and
  outputs. A baseline or manifest is a hint, not an independent skip authority.
  Keep historical exact passes across source changes; verify current command
  identity before using a clean-pipeline manifest. Use actual task semantics
  for both reuse and writer fencing; reclassify following writer boundaries,
  serialize genuinely opaque writers, and allow compatible candidates within
  a mixed stage to overlap subject to actual classification.
  Do not clear unrelated historical passes indiscriminately.
- Use an exclusively owned, atomically written JSON state store with exact
  digest records, optional audit streams and automatic post-write pruning. Keep
  configurable recent passing states per project/task and valid manifests;
  retain explicit pruning without scanning unchanged warm reads by default.
  Retain all valid historical states and manifests by default, avoiding
  grouping/sorting when no finite retention limit applies. Validate retained manifests and
  baseline entries against the surviving pass set during pruning, without
  reopening pass records for each reference. Remove invalid references without
  resurrecting revoked evidence. Support
  workspace-wide and per-task inherited-environment exclusion scopes. **Breaking:**
  the fresh store at `.blitz/state` does not read or migrate older evidence.

- Preserve executable-only `Command.demand!/2`, resolved command resource
  estimates, persisted Impact result records and positional child arguments.
  Reprofile inferred demand after mapping; retain explicit overrides. Restore
  serial admission when initial optional memory telemetry is unavailable,
  without bypassing unreadable finite limits or lost required telemetry.
- Validate benchmark fixture options, reject nonempty options in default
  workspace mode and align explicit planning's execution fail-fast default.
  Bound the external measurement watchdog and keep its stdin noninteractive.
- Redirect Unix command and inspector stdin through a fixed exec redirection.
  Document environment normalization and executable-text fallback.
  Bound optional supervision probes and preserve queued output on timeout.
- Normalize nested Git scope and changed-file coordinates, observe ignored
  conventional inputs and configured source/test/config paths, and check
  reachable pinned Git package closure before treating it as materialized.
  Scope unknown-state revocation to a conservative command family.
- Isolate private test fixtures outside the checkout, split independent
  discovery/lifecycle cases, reduce pure output child-VM launches, and use
  bounded fixture watchdogs and real peer-closure assertions where supported.
  Document planning differences instead of silently dropping options.
- Run every ExUnit case asynchronously. Isolate tests needing VM-global
  settings in child BEAMs, reuse explicit benchmark fixture execution, and
  synchronize lifecycle tests using observable readiness and monitors rather
  than sleeps, PID polling or elapsed-time thresholds.

### Removed

- Remove old-format evidence readers, custom JSON encoding and append-index
  scans. Do not restore retained Mix inspectors, dynamic preparation jobs,
  observation-cache frameworks, CPU elasticity or compatibility implementations
  from development experiments.

## [0.5.0] - 2026-11-27

### Changed

- **Breaking:** one resource-aware stage API, `Blitz.run/2` and `Blitz.run!/2`,
  replaces separate flat and staged executors. Even one batch is a stage;
  results are grouped by stage. Independent commands continue after a failure
  unless `fail_fast?: true` is selected; failed project chains remain blocked.
- Schedule CPU and estimated memory demand against one machine budget using
  advisory weighted admission, honoring Linux inherited affinity and visible
  cgroup v1/v2 limits (including reclaimable `inactive_file` memory accounting)
  and checking available memory on event-driven admission. Children inherit the
  caller's OS constraints without `taskset` core pinning.
- Use workload estimates and optional priority in command/task `resources`,
  rather than per-developer worker counts. Unknown memory defaults to serial
  admission; optional budget ceilings can only lower detected capacity.
- Route workspace and impact execution through the same scheduler. Include
  command resources in task-state fingerprints and invalidate old coverage with
  the new Blitz version. Preserve the existing dependency and source identity
  rules, output logs, bounded tails and per-project pipeline semantics.
- Keep live labeled output and add a ten-second progress report. Bound partial
  output lines as well as line counts; durable logs retain the original bytes.
- On hosts with GNU timeout and kill, supervise process groups and enforce
  deadlines without conflating a real exit code 124 with a timeout. Detached
  sessions and independently launched Blitz runs are not resource-contained.
- Default `isolation.hex_home` to `nil` so trusted workspace runs share the
  standard Hex cache instead of duplicating caches per project (opt-in
  per-project `isolation.hex_home` remains supported, and `HEX_API_KEY` is still
  cleared by default).
- Refresh development dependencies (`dialyxir ~> 1.4.9`, `ex_doc ~> 0.40.5`).

### Removed

- Remove the ineffective `isolation.lockfile` / `MIX_LOCKFILE` toggle (standard
  Mix reads `:lockfile` from `mix.exs`, not `MIX_LOCKFILE`).
- Remove Blitz.run_stages/2, Blitz.run_stages!/2, `max_concurrency`, stage
  worker caps, `parallelism` workspace configuration, machine-class multipliers,
  and workspace-specific `-j`/`--max-concurrency` parsing. No legacy adapters.
- Remove the separate `Task.async_stream` fanout and Collectable output path.
  Keep a single scheduler and streaming process execution path.

## [0.4.2] - 2026-11-26

### Added
- Added `emit_output?: false` to command and staged runs. Child output remains
  available in bounded result tails without being streamed to the caller, so
  orchestration layers can produce one concise aggregate report.
- Added an optional per-command `output_path` for complete durable combined
  output while the in-memory result remains bounded to its tail.

### Fixed
- Preserved the parent CLI's ANSI colors for streamed Mix commands, including
  ExUnit progress dots and compiler diagnostics, when child output is captured
  through pipes (including WSL). Quiet runs and explicit `--no-color` flags do
  not enable automatic coloring; command logs and result tails retain the
  output emitted by the child.
- Respected explicit `--color` and `--no-color` flags in configured task args
  as well as extra args when deciding whether to inject `--color`.
- Replaced sleep- and wall-clock-dependent concurrency tests with explicit
  worker synchronization and separated timeout classification from captured
  output retention.
- Fixed impact fingerprints for workspace projects in sibling repositories.
  Project files are now discovered from each project's own Git worktree, so an
  external source edit changes that project's task state instead of being
  incorrectly treated as an unchanged empty file set.

## [0.4.1] - 2026-07-30

### Fixed
- Fixed staged execution so the aggregate in-flight command count never
  exceeds the largest stage `max_concurrency`. In 0.4.0, each stage enforced
  its limit independently, so pipelined stages could exceed `-j N` in
  aggregate and `-j 1` was not actually serial.
- Fixed `parallelism.overrides` so a task-specific value can lower
  `parallelism.max_concurrency`. The workspace value is now a ceiling and the
  default for tasks without a task-specific limit; explicit CLI `-j` remains
  the highest-precedence pin.

## [0.4.0] - 2026-07-30

### Added
- Added `parallelism.max_concurrency` as a supported workspace configuration
  key that explicitly pins the effective concurrency of every workspace task.
  Effective concurrency now resolves as CLI `-j`/`--max-concurrency`, then
  `parallelism.max_concurrency`, then `parallelism.overrides`, then
  `round(base * multiplier)`, then `1`.
- Added Blitz.run_stages/2 and Blitz.run_stages!/2: staged command
  execution without barriers between stages. Commands form per-id pipelines —
  a later-stage command starts once every same-id command in earlier stages
  succeeded — while each stage keeps its own `max_concurrency` bound. A failure
  blocks same-id downstream commands and stops new launches.

### Changed
- Changed `Blitz.MixWorkspace.run!/3` and the impact runners
  (`Blitz.MixWorkspace.Impact.run!/4` and `run_many!/3`) to execute their
  planned stages through `Blitz.run_stages`, so task families overlap per
  project instead of forming workspace-wide barriers. A project's `test` can
  start as soon as that project's `compile` succeeded while other projects are
  still compiling; result persistence, summaries, and failure semantics are
  unchanged.
- Changed workspace configuration validation to reject unknown keys in
  `blitz_workspace`, `parallelism`, `isolation`, and per-task configs with an
  error listing the supported keys. Previously a misspelled key (for example
  `parallelism.max_concurency`) was silently ignored and could degrade the
  workspace to concurrency 1.

### Removed
- Removed `parallelism.env`. Configuring it now raises with a migration
  message pointing at `-j`/`--max-concurrency` or
  `parallelism.max_concurrency`.

### Fixed
- Fixed the `Blitz.MixWorkspace` moduledoc to state the real concurrency
  resolution order; it previously claimed per-task overrides took precedence
  over the workspace `max_concurrency` pin.

## [0.3.0] - 2026-05-05

### Added
- Added impact-aware `Blitz.MixWorkspace.Impact` planning and execution for
  task-state based workspace CI.
- Added `.blitz/test_state_v1` persistence with a compact exact task-state
  index for passed-result reuse.
- Added deterministic project, dependency, command, environment, and workspace
  hashing for Mix workspace tasks.
- Added `mix blitz.workspace.impact` for dry-runs, forced runs, and base/head
  change planning.
- Added `mix blitz.test_state.prune` for manual compact-store cleanup.
- Added clean-commit pipeline manifests for fast `run_many!` skips when an
  identical clean workspace CI pipeline has already passed.
- Added clean-baseline ledgers for baseline-aware dirty workspace planning.
- Added machine-readable decision coverage sources for exact task-state,
  clean-baseline, impacted, forced, and missing-baseline outcomes.
- Added unlocked Git dependency safeguards so unpinned Git dependencies without
  lockfile entries do not receive reusable deterministic skip evidence.
- Added guides for impact CI, persisted test state, and downstream integration.

### Changed
- Expanded HexDocs extras and package files to include the new guides.
- Changed default test-state retention from audit-style append streams to a
  compact local cache. Append-only `results.ndjson` and per-commit streams are
  now opt-in with `BLITZ_TEST_STATE_RETENTION=audit`.
- Changed `Blitz.MixWorkspace.Impact.run_many!/3` to snapshot workspace state
  once for the whole task list instead of replanning each task independently.
- Changed dirty-worktree planning to skip unimpacted project/task states when
  the current task state is covered by the latest clean baseline.
- Changed project dependency snapshots to include parsed `mix.lock` entries
  where available while still treating local path dependencies as source
  fingerprints.
- Changed `deps_get` task-state hashing to use dependency declaration state
  instead of dependency execution state, so local path dependency source edits do
  not force dependency fetches for reverse dependents.
- Changed dry-run baseline skip text to distinguish clean-baseline coverage from
  exact dirty-state memoization, including the coverage source and baseline
  availability for each decision.

### Fixed
- Ignored `.blitz/**` in git dirty-state, changed-file, and repo-file discovery
  so the test-state store cannot make itself look like impacted source input.
- Fixed `mix.lock` changes so lockfile output churn does not automatically
  select `deps_get`; dependency-sensitive tasks still rerun for the owning
  project and reverse local dependents.
- Fixed source-change impact planning so `deps_get` stays skipped unless a
  dependency declaration or project `mix.exs` changes.
- Fixed first dirty-run coverage for child README and source edits with root
  test splitting, including root projects that depend on child path packages.
- Fixed workspace invalidator handling so files such as
  `build_support/dependency_resolver.exs` and
  `build_support/workspace_contract.exs` are fingerprinted into the workspace
  task state and cannot be hidden by previously covered exact task states.

## [0.2.0] - 2026-04-07

### Changed
- Enriched `Blitz.Result` with bounded `output_tail`, explicit `failure_kind`,
  and structured failure metadata used by `Blitz.Error`.
- Reworked `Blitz.Error` to render actionable failure summaries with command,
  cwd, duration, reason, and a bounded output excerpt.
- Changed timeout handling to return structured timeout failures instead of
  exiting the caller process.

### Fixed
- Preserved the last output lines for failing commands so callers do not need a
  second repro to inspect the likely root cause.
- Reported worker crashes distinctly from normal non-zero command exits.

## [0.1.0] - 2026-03-19

### Added
- Initial release.

[0.6.0]: https://github.com/nshkrdotcom/blitz/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/nshkrdotcom/blitz/compare/v0.4.2...v0.5.0
[0.4.2]: https://github.com/nshkrdotcom/blitz/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/nshkrdotcom/blitz/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/nshkrdotcom/blitz/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/nshkrdotcom/blitz/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/nshkrdotcom/blitz/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/nshkrdotcom/blitz/releases/tag/v0.1.0
