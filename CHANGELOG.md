# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased] — Pass 1 candidate

- Extract a generic dynamically fed Scheduler; keep raw same-ID/result policy in
  Runner and workspace readiness/evidence policy in Impact.
- Replace retained inspection with resource-admitted fresh subprocesses and
  guarded independent metadata reuse.
- Start cold v3 current-variant records with owner-only publication, pending
  replacement and scoped revocation; leave v1/v2 state untouched.
- Narrow environment identity to relevant and declared keys while passing the
  full effective environment. Separate stable command variant and current input.
- Remove audit/retention/prune and retained session machinery. Adapt maintained
  harness interfaces; full runtime quality and performance qualification pending.

- Add a bounded cold comparison with explicit planned pairs, matched CPU
  receipts, an opt-in instrumented 0.5 comparator and separate overlap traces.
- Reuse readiness order and same-boundary materialization checks without
  weakening post-command verification. Runtime qualification remains pending.

- Perform eligible inspections within preparation and verification workers,
  with separate admission under constrained memory or aggregate inspection.
- Release raw same-ID successors directly and batch workspace readiness
  submissions before releasing admission. Drain the shared queue in a single
  pass and settle fail-fast cancellation without per-job requests.

- Derive capacity and headroom from one set of resource observations and use
  the current discovery sample for initial admission without another probe.
- Construct live workspace occurrences directly; reserve advisory plans for
  planning/dry-run, and group actual summaries once by specification.

- Register process and temporary-resource guardians at creation, without
  coordinator authorization round trips. Keep reservations until cleanup is
  complete, including after invocation-owner or coordinator death. Read output
  metrics from their existing per-attempt store instead of a duplicate message.

- Keep only current project-chain heads in workspace readiness and conflict
  checks. Retire completed observations, retain compact result summaries, and
  discard blocked project suffixes directly. Resolve invocation project selection once.
- Fence later preparation while an earlier opaque callback is ready or active,
  and discard later prepared observations before opaque evaluation.

- Route ordinary commands directly to readiness when neither prerequisite nor
  evidence/output observation is needed and their conflict scope is known or
  irrelevant. Avoid constructing unused evidence records for ordinary results.
- Read published observation facts without acquiring refresh tickets; withdraw
  the previous publication before a refresh, including a canceled refresh.
- Reuse normalized task configuration and avoid executable fingerprint work
  for command variants that cannot identify evidence.
- Invalidate resolved dependency roots and declared configuration inputs after
  fresh project evaluation; unknown resolution conservatively invalidates all facts.
- Bind workspace membership to invocation selection and share its semantic hash
  per task variant rather than rediscovering and hashing all projects at every
  occurrence. New invocations rediscover configured projects.
- Rebuild terminal inventories while sharing current leaf reads within a single
  verification. Independent verifications still require their own fresh reads.
- Publish mutation revisions in one row, independent of cached fact count, and
  cover filesystem-root mutations.

## [0.6.0] - 2026-11-28

### Added

- Forward shared runner options through workspace and impact APIs and CLI,
  with explicit child-argument passthrough, explain/diagnostic modes and
  separate queue/admission metadata.
- Add bounded memory-wait retries and telemetry-degraded/recovery diagnostics,
  with deterministic resource-provider coverage.
- Add opt-in experimental Linux CPU elasticity using scoped utilization and
  pressure observations; nominal admission remains the default.
- Add evidence opt-out and explicit semantic keys for opaque callbacks,
  migration/measurement guides, runnable examples and CI/benchmark tooling.
- Add bounded output chunk/byte/line and processing/IO measurements, planning
  and storage counters, and explicit unavailable-metric reasons in benchmarks.

- Add `extra_config_inputs` as additive declarations per workspace project or
  canonical external path root, including ignored configuration files.

### Changed

- Retain a lazy paired isolated inspector across compatible request-local Mix
  evaluations with bounded correlated frames, runtime checks, guardian cleanup
  and admission-accounted idle reservations. Use conventional configuration
  guards by default, independent of task argv, with effective env identity.
- Schedule only real requested occurrences; yield required acquisition at
  readiness, verify it and reprepare the dependent. Ordinary workspace runs use
  the same mechanism. Advisory planning does not launch an inspector.
- Share current canonical root inventory, content and snapshot facts for an
  invocation, invalidate on mutation and require post-completion read starts
  for terminal verification. Retain full validation and closure identities.
  Coordinate shared facts and retained requests with monitored invocation-local
  keyed handoff, without distributed lock retry delays.
- Remove the full-source configuration fallback and materialization projection
  path. Retain flat consumer-resolved path graphs and pre/post evaluation checks.
  Reuse validated index records and prune only after writes or explicit request.
- **Breaking:** use one validated v2 exact-state index, structural JSON,
  pending/failure revocation and exclusive local store writes. Old v1 state
  is not reused or modified; explicit store roots use a v2 subdirectory.
  Warm runs validate current inputs and retain per-task summaries.
- Separate detected hard capacity, explicit ceilings, live headroom and
  outstanding peak reservations; use a dynamic baseline and per-observation
  launch debits to permit upward recovery without routinely double-charging
  live allocations, with stricter fallback under observed pressure. Account
  fractional CPU quotas in
  millicpus and size OS children independently of parent BEAM schedulers.
- Use argument-aware, machine-independent Mix resource priors; exclude
  advisory scheduling hints and host budgets from semantic evidence identity.
- Verify task inputs at ready/execution boundaries and after validation;
  avoid caching mutable or unknown state. Treat acquisition as materialization
  with verified applicable resolved dependencies and prerequisites (including
  environment, target and acquisition restrictions). Keep the coordinator
  responsive via monitored, resource-accounted preparation and verification.
- Move operator-specific invalidator paths to explicit consumer policy;
  custom/opaque task semantics require declared keys or run without reuse.
- Stream/share file hashes, prune irrelevant trees, bound planning work,
  avoid redundant inspection/index scans and retain crash-safe output tails
  with less per-line term copying.
- Check the project scope in one tagged Git inventory query. Reuse canonical
  file-entry encoding across validation categories and load the compiled
  inspector on compatible runtimes, compiling the same source otherwise.
- Preserve exact executable and argv; use explicit color flags instead of
  implicit Mix-to-Elixir invocation rewriting.

### Fixed

- Propagate transitive local/external path dependency and lock/config changes;
  inspect sibling worktrees even when the root repository is clean.
- Treat failed Git/dependency/file inspection and corrupt evidence as unknown,
  not empty state or a passed result; preserve latest failed outcomes.
- Recheck missing dependency checkouts, deduplicate equivalent preflights,
  and reevaluate downstream work after mutations. Preserve unrelated passes
  when a standard fetch has known owned lock and checkout paths.
- Encode ANSI/control-character output as valid JSON, validate record
  identity structurally and publish exact-state indexes atomically with
  deterministic persisted publication ordering and audit history preservation.
- Distinguish infeasible memory estimates from temporary shortage and telemetry
  failure; reject estimates beyond the reserve-adjusted physical maximum and
  retry even with no active jobs using one run-wide wait allowance.
- Inspect dynamic Mix configuration and literal lockfiles in a matching
  isolated Elixir process without running app configuration/task aliases or
  allocating dependency-name atoms in the parent.
- Preserve child argument ordering, reject misspelled impact options before
  execution and keep one output request per flushed line.
- Preserve exact exit status, failure propagation, stage result order,
  process cleanup and bounded output across the refactor.
- Retain crashed-worker reservations and mutation fences until process guardians
  acknowledge cleanup, while observing fail-fast immediately. Keep opaque
  preparation callbacks behind earlier conflicting validation finalization.
- Include ignored formatter/Credo configuration, literal selected input and
  required-check patterns, and explicit formatter configuration paths in current
  snapshots. Reevaluate newly created matching files and fail closed on traversal
  errors or unsupported external/dynamic selections.

### Removed

- Remove independent root-clean pipeline fast skip, baseline/manifest skip
  authorities, legacy index fallback and custom JSON parsing.
- Remove implicit repository-specific source-overlay defaults and the old
  acquisition lockfile self-invalidation policy; use declared invalidators
  and actual resolved lock identity.
- Remove automatic ANSI executable substitution; no hidden child VM tuning.
- **Breaking:** remove flattened resource-discovery CPU/memory fields and the
  old scalar headroom accessor. Use millicpus and tagged memory observations;
  explicit ceilings do not stand in for unknown planning headroom.

### Compatibility and limitations

- Keep Elixir `~> 1.18` and zero third-party runtime dependencies; explicitly
  declare the OTP `:crypto` application used by hashing.
- Normalize explicit child environment overrides with last-wins semantics,
  including nil unsets. Preserve partial resource overrides when mapping commands.
- Reject run-wide impact configuration inside individual task specifications,
  unknown reserved CLI switches and the removed acquisition lockfile policy.
  Custom validation contracts and opaque callbacks require explicit stable keys
  for reuse; `cache?: false` producers always execute.
- Preserve prior audit history when switching to compact retention. Compact v2
  retention keeps the latest eight keys per project/task by persisted publication
  sequence, independently of equal or backwards wall-clock timestamps.
- Order semantic writers against affected readers using current dependency
  scopes, while retaining independent read-only and disjoint-writer overlap.
  A skipped or blocked occurrence never becomes a fabricated successful result.
- Evidence does not restore build, PLT or documentation artifacts. Inputs must
  remain stable; pre/post checks do not prove absence of arbitrary external ABA
  changes. Unverifiable toolchains or inspection capacity produce unverified
  execution instead of reusable evidence.
- An unset Mix environment or unresolved project CLI target preference may make
  direct inspection uncertain; actual commands still execute without reusable
  evidence. Executable formatter/Credo configuration needs an explicit consumer
  contract instead of inferred standard-task reuse.
- Resource estimates and visible OS constraints remain advisory. Hidden cgroup
  ancestors, detached process sessions and separate invocations are not contained.
  The CPU experiment remains disabled by default on every platform; unsupported
  or inconsistent pressure scopes fall back to nominal admission.
- Live impact execution builds lightweight scheduling slots instead of eagerly
  computing a provisional full plan. Concurrent resource-accounted observation
  workers and guarded local configuration reuse avoid repeated child inspection;
  current task fingerprints and pending/pass publication remain authoritative.
- Add opt-in `extra_config_inputs` for conventional configuration dependencies,
  `read_only?: true` to separate mutation scope from reuse, and `required_outputs`
  to bind validation reuse to declared generated regular files. No artifact
  restoration or implicit output inference is introduced.
- Limit scoped writer invalidation to owned project evidence. Transitive exact
  fingerprints continue to protect dependent tasks, including external projects.
- Run independent fixture modules asynchronously, bound integration concurrency,
  shorten the actual inspector deadline fixture and retain real process cleanup.
- Run equivalent-work benchmark point gates before one full release check per
  supported toolchain. Keep broader stress experiments opt-in; unavailable
  attributable memory is reported without a memory acceptance claim. No measured
  speedup is claimed.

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
