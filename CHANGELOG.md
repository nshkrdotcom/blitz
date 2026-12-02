# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.6.0] - 2026-11-01

### Upgrading from 0.5.0

- Impact starts a fresh evidence store in `.blitz/state`. The first run must
  establish new passes. Blitz does not read or migrate `.blitz/test_state_v1`.
  If you set `store_dir:`, choose an empty directory or an existing 0.6.0 store.
  Relative store paths now resolve from the workspace root.
- The stage API and grouped results from 0.5.0 still apply. Ordinary workspace
  runs execute without reading or updating Impact evidence. Elixir `~> 1.18`
  is required. Blitz uses OTP ports and has no third-party runtime dependencies
  or native compilation step.

### Impact and workspace tasks

- A skip now requires a current, exact passing record. Clean baselines and
  pipeline manifests refer to those records. Impact rechecks the actual
  command, inputs, dependency materialization and declared output paths before
  accepting a clean manifest. It revokes a pass before execution and publishes
  a new one only after the command succeeds with stable, known inputs.
- Historical passes survive a change from A to B and back to A. When inputs
  are unknown at launch, Impact revokes passes for the matching command
  family. Compact mode keeps all valid passes and manifests by default.
  Set `keep_per_task` or `keep_manifests` to retain only recent entries.
  Pruning removes invalid references after recorded work or manifest
  publication and normally leaves unchanged warm runs alone. Writers and
  pruning take an exclusive store lock. Audit streams remain opt-in.
- Evidence now includes the effective child environment, executable and
  toolchain observations. Resource estimates no longer invalidate passes.
  Workspace or task `env_inputs` can narrow the inherited environment in the
  hash. Explicit overrides, removals and protected toolchain variables still
  participate. Use `inputs` for extra files, `requires` for launch prerequisites
  and `required_outputs` for paths that must exist to publish or reuse a pass.
- Ordinary preflight reads literal Mix configuration and checks the filesystem,
  including the fixed-path bootstrap case. Set `preflight?: :inspect` for
  ordinary tasks that need dynamic discovery. Impact evaluates dynamic
  configuration in a fresh child with a bounded inspection deadline. Failed
  discovery alone never authorizes automatic acquisition. Impact rechecks a
  planned acquisition when it becomes ready.
- Dependency checks follow active declarations, transitive path dependencies
  and reachable locked packages, including pinned Git checkouts. Input
  profiles cover ignored conventional source and test files, configured
  compiler and test paths, docs extras and supported formatter and Credo
  selectors. Git change paths now use workspace coordinates in nested
  repositories and worktree subdirectories.
- Impact classifies the mapped command before reusing a result or allowing
  overlap. Mutating format commands, overridden aliases and opaque writers
  normally run alone. A newly discovered writer waits for active work to drain
  and retries exclusively before launch. A custom validation can declare
  `read_only?: true` and identify its semantics with an `evidence` string.
- Impact maps each original command once. Automatic acquisition uses the
  validation's mapped ID, working directory and environment overrides.
  Acquisition-specific environment keys survive. A mapper can rename a project
  ID without turning it into a path.

### Command execution and resources

- CPU quotas, budget ceilings and command estimates can be fractional. Mix
  task estimates now depend on argv. Mapped commands keep explicit overrides
  and get new defaults for inferred demand. Read the resolved estimates
  from the command struct's `resources` field.
- Memory admission accounts for outstanding reservations and visible finite
  limits. The idle scheduler waits up to `memory_wait_timeout` (default
  5,000 ms) for transient pressure to ease. Missing optional telemetry at
  startup permits serial work. Losing a required reading blocks new work.
- `Blitz.MixWorkspace.run!/4` accepts runner options directly. Both workspace
  CLIs accept `--blitz-*` runner switches, including CPU and memory ceilings
  and separate execution and memory-wait deadlines. Bare child arguments
  are preserved. Put child flags after `--` on the Impact CLI.
- Executable lookup respects the child's working directory and requested
  `PATH`. Streamed Mix commands preserve argv and use child-local ANSI
  settings. Unix commands and inspectors receive EOF on stdin via a fixed
  shell redirection. Shell environment normalization and executable-text
  fallback can apply. Timeout handling preserves queued output and bounds
  helper probes and signaling. Finite deadlines still require GNU `timeout`
  and an external `kill` on Unix.

### Performance

In seven matched pairs per scenario on candidate `b1406ba`, before the
nested-input fingerprint fix, the batch of 100 short commands took
30.8% less time with default admission and 34.4% less with an explicit budget.
Ordinary compilation and pinned acquisition remained broadly comparable.
Fresh Impact verification added latency. Median warm time rose from 9.3 to
51.5 ms in the literal fixture and from 8.0 to 606.2 ms in the fixture that
needed dynamic inspection. The revisions ran the same observed compiles under
different verification guarantees. See [Benchmarking](guides/benchmarking.md)
for the fixtures, timings and reproduction procedure.

### Fixed

- Conventional parent inputs remain in scope below a nested `mix.exs`, so a
  changed nested test invalidates the parent's passing evidence. Git and
  filesystem scans exclude the parent project's generated roots and state
  storage consistently. Independent nested projects outside conventional
  input trees remain isolated. See [Impact CI](guides/impact_ci.md).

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
