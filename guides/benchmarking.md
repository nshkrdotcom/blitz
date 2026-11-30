# Qualification and benchmarking

Blitz ships executable examples, a local CI entry point, and a benchmark harness.
The harness measures actual subprocess work and real disposable Mix projects. It
ships no performance results. A faster run is useful only after its actual work,
exit statuses, output, materialization, and exact skip set have been checked.

## Qualify the implementation first

Run the Linux release qualification from a clean committed checkout:

```sh
bash scripts/qualify-release.sh
```

The script uses installed native asdf toolchains: Elixir 1.18.4/OTP 27 and
Elixir 1.19.5/OTP 28. It selects the latest installed patch of each OTP major,
verifies the actual runtime, and uses separate checkouts and Mix/Hex homes.
It does not change active asdf selections or install toolchains. Network
access is needed for development dependencies, and the 0.5.0 commit must be
in local Git history for benchmark acceptance. First it compares
forced, unchanged warm, dirty and cold workspace runs and a raw CPU workload
using controlled estimates; it stops at the first failed point gate. Then it
runs one complete release check per supported toolchain, including local Hex
archives. Additional stress, fixed-seed, quota and memory experiments remain
explicit diagnostics, not unconditional release gates.

The command prints one live log to follow from startup through benchmark
acceptance. With the default output directory, open a second terminal and run:

```sh
tail -n 40 -F .blitz/qualification/live.log
```

Individual gate logs, command statuses, NDJSON and raw benchmark output remain
under `.blitz/qualification/` for diagnosis and checkpoint verification. A
failure prints its gate, exit status, log path and log tail. Paste that report back for diagnosis. Run the same command again to
reuse passed gates with intact logs and benchmark records for the same commit,
toolchains, host boot, and repeat count. A corrective commit starts a new run.
`--fresh` starts a new run for the same inputs and subsequent invocations resume
that run. Use `--log-dir PATH` for a different evidence directory and
`--repeats N` to change the default of three repetitions, with a minimum of three.

`--checks-only` runs both native quality suites without benchmarking; it is not
release qualification. Quality runs explicitly limit BEAM schedulers to four
and ExUnit concurrency to two. Benchmark runs use native hardware capacity
without injected scheduler flags. Run on an idle host.

The comparison requires equivalent work, at least three repeats per comparable
pair and baseline coverage for all five release scenarios. It exits unsuccessfully
for a median wall-time increase above 10%, or an attributable peak-memory increase
above 20% when both sides have measurements. The built-in harness cannot attribute
shared cgroup lifetime peaks to one workload. Missing attributable peaks are
reported explicitly; no memory acceptance claim is made. Use `--point-gate` to
check only the supplied comparable pairs before committing to the full release. Run on an otherwise idle host for comparable
timings. macOS smoke, hosted CI, and other physical hardware remain separate
qualification evidence.

Use Elixir 1.18 or later with its compatible Erlang/OTP toolchain. Install the
development dependencies and run the checks with their actual exit statuses:

```sh
elixir --version
mix --version
mix local.hex --force
mix local.rebar --force
mix deps.get
mix format
mix format --check-formatted
mix compile --warnings-as-errors
mix test --warnings-as-errors
mix credo --strict
mix dialyzer
mix docs --warnings-as-errors
bash scripts/smoke_examples.sh
bash scripts/ci.sh
mix hex.build
```

`scripts/ci.sh` is the canonical full local sequence. Its default release check
includes example execution, a local Hex build, and package inspection through
`scripts/check_package.exs`. `--no-package` omits packaging for a development
iteration; it does not satisfy the release gate. `--log-dir PATH` chooses the
command-log directory. The workflow in `.github/workflows/ci.yml` invokes the
same sequence on the minimum and newer Linux toolchain pairs and runs a macOS
smoke job. A local run is not evidence that a hosted job ran.

The macOS job ensures GNU `gtimeout` is available, installing Homebrew `coreutils`
when needed, so the workspace example can use bounded dependency inspection.

Run targeted suites after changes; reserve the full sequence for final acceptance.
Use varied ExUnit seeds only when investigating order-dependent failures. Tests that require actual process group
support must exercise GNU `timeout` (`gtimeout` on macOS) and `kill` when available;
deterministic admission/provider tests remain platform independent. Resolve
warnings, flaky synchronization, incorrect typespecs, and leaks instead of
disabling their checks.

The examples can also be run individually:

```sh
mix run examples/raw.exs
mix run examples/workspace.exs
```

They assert result behavior, create disposable data, and clean it up. The workspace
example uses real compile/test/format commands, actual local dependencies, warm
evidence, selective edits, CLI passthrough, and recovery after deleting a checkout.
No network service is required for its local Git dependency fixture.

## Run a measurement

```sh
mix run bench/run.exs -- --mode nominal --scenario cpu --repeats 5
mix run bench/run.exs -- --mode elastic --scenario io --repeats 5
mix run bench/run.exs -- --mode strict-memory --scenario memory --repeats 5
mix run bench/run.exs -- --mode fixed --cpu 2 --scenario heterogeneous --repeats 5
mix run bench/run.exs -- --mode sequential --scenario cpu --repeats 5
mix run bench/run.exs -- --scenario workspace-cold --repeats 5
mix run bench/run.exs -- --scenario workspace-warm --repeats 5
mix run bench/run.exs -- --scenario workspace-dirty --repeats 5
mix run bench/run.exs -- --scenario workspace-docs --repeats 5
mix run bench/run.exs -- --scenario workspace-force --repeats 5
mix run bench/run.exs -- --scenario workspace-missing-deps --repeats 5
mix run bench/compare.exs -- .blitz/bench/results.ndjson
```

The modes are `baseline`, `nominal`, `elastic`, `fixed`, `strict-memory`, and
`sequential`. Fixed mode requires `--cpu`; its budget is an admission limit, not a
general worker-count setting. In the known unit-weight raw fixture it corresponds
to the expected concurrency ceiling. Elastic mode requires automatic CPU capacity.
Strict memory is a private harness comparison using the stricter accounting bound
with elasticity disabled, not a public library configuration option. Sequential
workspace comparisons support cold and forced execution, where equivalent direct
Mix work is defined.

The raw scenarios perform fixed seeded SHA-256 work, real file I/O plus waiting,
heterogeneous work with a straggler, or delayed bounded memory allocation. Workspace
scenarios create two projects with a path dependency, real source and tests, and
for missing-deps a local Git dependency. Warm scenarios prime before timing;
dirty/docs scenarios edit the relevant input; force validates all requested work.
Missing-deps removes an expected checkout and checks that acquisition restores it.
Execution receipts in the excluded `.blitz/bench-proof` directory check work
equivalence without changing the measured projects' semantic inputs.

| Option | Meaning and default |
| --- | --- |
| `--repeats` | Positive repetition count; 3; increase if measurements are noisy |
| `--seed` | Fixture seed; 20261128 |
| `--jobs` | Raw command count; 8 |
| `--iterations` | Work per CPU fixture; 400000 |
| `--delay-ms` | Nonnegative waiting/allocation delay; 500 |
| `--allocation-mib` | Bytes retained by each memory fixture, in MiB; 16, maximum 128 |
| `--cpu`, `--memory-mib` | Optional explicit positive admission ceilings |
| `--diagnostics` | `off`, `summary`, or `trace`; compare with identical work |
| `--estimates` | `controlled` equal resource estimates or each release's `defaults` |
| `--telemetry` | Optional before/after pressure samples, outside timed execution |
| `--fixture-dir` | Harness-owned disposable fixture directory |
| `--output` | NDJSON destination; `.blitz/bench/results.ndjson` |

No child BEAM configuration flags are injected. Controlled demands are fixture
estimates, not measured memory peaks. The bounded memory fixture does not attempt
to cause OOM on a shared host. Use an authorized isolated cgroup for tight-memory
experiments and record the actual constraint.

Only a directory bearing the harness's exact ownership marker may be replaced.
A fixture lease prevents a second harness process from deleting an active fixture.
After a crash, verify that the owning benchmark has stopped before manually
removing that fixture lease. Use separate fixture paths for concurrent runs.

## Compare the baseline and policies

Use the original baseline commit if it is available in the local history. No
original archive is needed:

```sh
git worktree add --detach /tmp/blitz-0.5.0 42394bd
(cd /tmp/blitz-0.5.0 && mix deps.get && mix compile)
mix run bench/run.exs -- --mode baseline --baseline /tmp/blitz-0.5.0 --scenario cpu --repeats 5
mix run bench/run.exs -- --mode nominal --scenario cpu --repeats 5
bash bench/sweep.sh --baseline /tmp/blitz-0.5.0 --repeats 5
```

The current harness runs its baseline adapter inside the baseline checkout using
the old APIs. The old workspace API cannot forward runner budgets; those budgeted
baseline workspace combinations are rejected. Raw baseline comparisons support
explicit budgets. A baseline false skip fails the work-equivalence gate. Preserve
its failure evidence and compare correctly executed work separately.

Use the same toolchain, host/cgroup, fixture paths, cache state, arguments, data,
and resource estimates for a controlled comparison. Also run a separately labeled
comparison of each release's defaults. Raw or forced work compares scheduler
throughput; warm exact skips measure evidence planning and verification separately.
The fixed sweep includes 1, 2, 4, and successive powers up to detected capacity,
plus an odd final capacity. It is a best-observed reference, not a proof of an
optimal schedule.

The synthetic policy matrix has its own command and schema:

```sh
mix run bench/run.exs -- --scenario matrix --output .blitz/bench/policy.ndjson
```

These records exercise fractional, odd, and large CPU capacities; parent scheduler
separation; dynamic versus strict memory; cached-sample debits and recovery;
telemetry loss; physical infeasibility; and the two-window CPU experiment. They
are explicitly synthetic. They are not measurements of a fractional CPU quota,
a large host, or elapsed hardware performance.

## Qualification matrix

Run at least three repeats, preferably five, of homogeneous CPU, I/O/waiting,
heterogeneous/straggler, and real multi-project cold/warm/dirty/forced work on the
available host. Compare baseline and nominal, fixed budgets up to capacity,
dynamic versus strict memory with equal estimates, and elastic on/off where the
pressure provider can prove a suitable scope.

| Dimension | Cases to measure when available |
| --- | --- |
| CPU | 1, 2, 0.25/1.5/1.9/3.9 fractional, 3/5 odd, 8, 32, 64, 128+ |
| Memory | Tight/abundant, startup dip and recovery, delayed allocation, returning external pressure, baseline reset, cached-sample debit |
| Platform | Linux host, cgroup v1/v2, affinity restriction, macOS, unavailable telemetry |
| Work | Short/long CPU, I/O, memory, mixed, straggler, large versus small projects, actual compile/test/format/docs/Credo/Dialyzer where feasible |
| State | Cold deps/build/store, exact warm, dirty docs/test/source, transitive/sibling changes, partial builds, missing artifacts |
| Concurrency | Fixed sweep, nominal/elastic, independent stores in separate invocations |
| Storage | Actual normal SSD and slower storage where available |

Use permitted affinity and cgroup constraints. Do not alter a shared
host's controls or induce external load without authorization. List every unmeasured
row and the reason. If telemetry scope is unsuitable, record nominal fallback,
run deterministic elasticity tests, and mark the physical effect unmeasured.
Unavailable broad hardware coverage does not justify inventing measurements or
claiming universal scaling.

## Measurements and interpretation

Physical records use `blitz-benchmark-v1`; policy records use
`blitz-policy-matrix-v1`. Preserve raw NDJSON and command/event logs alongside the
human comparison. Records include source version/commit/dirty state, seed and
fixture manifest, expected and actual work, options, OS/toolchain/capacity/scope,
parent schedulers, wall time, command and queue durations, concurrency, resource
reservations, memory baseline/headroom/debits, admission reasons, and available
planning/file/Git/inspector/pressure counters. Missing observations use null
with a reason. Reservations and wrapper RSS are not workload memory measurements.

The `output_processing` record reports observed chunks, raw bytes, completed
lines, output-processing time, and raw-log/display IO time. It distinguishes
complete command observations from partial crash observations. Timing counts
completed operations; it does not estimate unfinished crash-time work. Baseline
and direct sequential execution report unavailable output instrumentation with a
reason instead of substituting zeros.

The timed interval includes planning, queueing, execution, post-verification,
publication/pruning, and completion validation. Fixture creation and warming are
reported separately. Impact counters are captured before owner teardown; the full wall interval
includes teardown. Optional telemetry probes run outside the interval and report
their overhead. Event collection measures its own sink time. Compare diagnostics
off/on with otherwise equivalent work to quantify its cost.

Cgroup lifetime memory peaks are shared-scope high-water marks unless the scope is
known to contain only this run. The harness does not reset a shared cgroup or call
that reading an attributable workload peak. Collect a trustworthy dedicated-scope
peak externally where needed, with swap/OOM/high events and CPU throttle/PSI deltas.
Keep unavailable measurements unavailable.

Report medians, min/max or dispersion, repeat counts, and work equivalence. Increase
repeats when noise overlaps a gate. Investigate nominal median wall regressions
above 10% or trustworthy peak-memory increases above 20% against equal baseline
work. Isolate inspection/planning, scheduling, and storage costs; fix avoidable
regressions and rerun. Document any measured correctness-required tradeoff. Check
actual reductions in redundant file reads, redundant metadata reads, and repeated acquisition
instead of making unmeasured speed claims.

Correctness remains mandatory: no unsafe skip, extra OOM, misclassified exit or
timeout, lost output, leaked child, or unsafe pressure admission. Examine dynamic
and strict memory under late allocations and returning pressure, including demand
not yet allocated across fresh observations. Correct any demonstrated safety issue
conservatively, update its tests/docs, and rerun affected gates.

The CPU experiment stays **disabled by default throughout 0.6.0**. A future default
recommendation requires at least 10% median improvement in two relevant
underutilized scenarios, no more than 5% median regression on representative
CPU-heavy/mixed work, no safety or major pressure regression, measurable probe
overhead below 2%, and reproducible evidence on multiple hosts. Insufficient
evidence means retaining the disabled default.

## Release stopping point

After corrections, rerun the complete local CI sequence and package inspection.
Review source/diff, versions, changelog history, guide registration, examples,
strict CLI behavior, zero runtime dependencies, and package contents. Record
commands, statuses, logs, counts/skips, toolchain/platform, measured comparisons,
and actual remaining limitations. A failed or unrun mandatory gate means the
release is not fully qualified. Building a local Hex archive does not authorize
tagging, pushing, or publishing it.

For the representative Linux comparison, run
`bash bench/lean-ab.sh --representative --count 20` from the repository.
Add `--smoke` to check one Cold and Warm sample for each pipeline. The driver
prints its output directory and records work-equivalence failures separately
from paired timing results. It prints an exact command to follow progress.
Separate Cold development runs report sampled process-tree PSS from Linux
`/proc` as a userspace memory estimate.

For bounded developer-cold investigation, use
`bash bench/lean-ab.sh --cold-only --max-cpu 4 --diagnostics` (10 projects,
one timing pair plus separate candidate and retained traces). Use a numeric
ceiling that both versions can attain. `--pairs 3` alternates the timing order;
`--released` explicitly adds the benchmark-instrumented 0.5 comparator.
`--retained-ref be87537` selects the pre-fix candidate for before/after
comparison. The focused command fails for absent historical refs, missing or
rejected planned samples, unlike receipts/fixture, or unequal effective CPU
budgets. Traces report observed interval coverage and overlap, not additive
wall time. See the bounded cold comparison section of `bench/README.md` for artifacts and
interpretation. One pair is smoke only; three matched pairs
are evidence, not release qualification.
