# Measuring Blitz

This harness creates actual subprocess work and disposable Mix projects. It
contains no saved performance results. Run it in the toolchain and OS being
qualified, after focused quality gates pass. Run full release CI after
performance qualification. `mix run` must use Elixir 1.18 or newer.

## Commands

```sh
mix run bench/run.exs -- --mode nominal --scenario cpu --repeats 5
mix run bench/run.exs -- --mode elastic --scenario io --repeats 5
mix run bench/run.exs -- --mode strict-memory --scenario memory --repeats 5
mix run bench/run.exs -- --mode fixed --cpu 2 --memory-mib 2048 --scenario heterogeneous
mix run bench/run.exs -- --mode sequential --scenario cpu
mix run bench/run.exs -- --scenario workspace-cold
mix run bench/run.exs -- --scenario workspace-warm
mix run bench/run.exs -- --scenario workspace-dirty
mix run bench/run.exs -- --scenario workspace-docs
mix run bench/run.exs -- --scenario workspace-force
mix run bench/run.exs -- --scenario workspace-missing-deps
mix run bench/run.exs -- --scenario matrix --output .blitz/bench/policy.ndjson
mix run bench/compare.exs -- .blitz/bench/results.ndjson
```

Modes are `baseline`, `nominal`, `elastic`, `fixed`, `strict-memory`, and
`sequential`. Strict memory uses the internal runner comparison policy, with
elasticity off; it is not a new public runner option. `fixed` requires an explicit
whole-CPU budget. Elasticity requires automatic CPU capacity. Sequential raw work
uses `System.cmd/3`; sequential workspace cold/forced scenarios invoke the same
actual Mix commands without an impact cache. Other workspace states are not
defined for sequential Mix.

Other options are `--seed` (20261128), `--repeats` (3), `--jobs` (8),
`--iterations` (400000), `--delay-ms` (500), `--allocation-mib` (16, maximum 128),
`--cpu`, `--memory-mib`, `--diagnostics off|summary|trace`,
`--estimates controlled|defaults`, `--telemetry`, `--fixture-dir`, and `--output`.
Every count must be positive except the nonnegative delay. Values in parentheses
are defaults. These are workload controls, not recommended production budgets.

CPU jobs perform a fixed seeded SHA-256 loop. I/O jobs write/read an actual MiB and
wait. Heterogeneous jobs mix these and include a longer CPU straggler. Memory jobs
delay allocation, retain the configured bytes, then verify their digest. The
explicit raw demand is one CPU and 384 MiB plus allocation size per child; it is
an estimate of a child VM and fixture, not an observed peak. No child VM flags are
injected. Use a disposable constrained environment for tight-memory experiments;
the bounded fixture does not attempt to induce OOM on a shared host.

Workspace fixtures contain two real Mix projects, with alpha depending on bravo,
actual modules and ExUnit tests. Cold has no prior builds/evidence. Warm primes
the same pipeline before timing. Dirty changes alpha's source; docs changes a
README; force executes all requested work. Missing-deps uses a local Git
dependency, deletes its fetched checkout after warming, and requires actual
acquisition to restore it. That writer revokes alpha's earlier validation evidence:
the measured run executes alpha's fetch, compile and test, and skips bravo's two
validations. The fixture lists bravo before alpha so explicit acquisition stages
resolve dependency writers before their consumers. No network services are needed.
Tests write independent receipts under the fixture's excluded `.blitz` directory,
outside the project input roots, and measured execution sets, skip
counts, receipts and materialization are checked. An extra or missing execution
is a failed work-equivalence gate, not a speed improvement.

Controlled estimates put the same CPU/memory demand on both versions' workspace
tasks. `--estimates defaults` compares each release's end-user defaults instead.
Keep these comparisons separate. The measured wall interval includes impact
planning, admission, commands, post-verification, store publication, and owner teardown. The stopping timestamp is taken as soon as the public
invocation returns; receipt/identity validation and fixture creation/priming
are outside that interval.

## Baseline and sweeps

Create a separate baseline worktree and prepare its development dependencies:

```sh
git worktree add --detach /tmp/blitz-0.5.0 42394bd
(cd /tmp/blitz-0.5.0 && mix deps.get && mix compile)
mix run bench/run.exs -- --mode baseline --baseline /tmp/blitz-0.5.0 --scenario cpu
mix run bench/run.exs -- --mode nominal --scenario cpu
bash bench/sweep.sh --baseline /tmp/blitz-0.5.0 --repeats 5
```

The baseline child uses the same harness and fixture path inside that checkout,
calling only 0.5.0 APIs and rejecting a different loaded release. Old workspace APIs cannot forward runner budgets, so
explicit budgets on baseline workspace runs are rejected; raw comparisons support
them. A baseline incorrect skip makes the harness fail, including when v1 evidence
suppresses required materialization. Do not count a false skip as a performance win.

The sweep runs baseline when supplied, nominal, elastic, strict memory and fixed
budgets 1, 2, 4, … up to detected capacity, also including an odd final capacity.
It covers CPU, I/O, heterogeneous, delayed allocation, and cold/warm/dirty/forced
workspace scenarios. It appends physical NDJSON and writes a separate synthetic
policy matrix. Fixed budgets describe admission capacity; they are equivalent to
job counts only for the known unit-weight raw fixture.

The default generated fixture lives in a stable path under the OS temporary
directory, outside the checkout and its Git ignore rules. Only a directory with
the harness's exact ownership marker may be replaced. A separate fixture lease
prevents concurrent deletion; a crash requires checking that the benchmark is
stopped before removing that fixture lease manually. Use different fixture paths
for deliberately concurrent invocations. Do not choose an existing user directory.

## Records and interpretation

Physical NDJSON contains source version/commit/dirty state, seed, fixture manifest,
expected/actual work, explicit options, OS/toolchain/capacity/scope, full wall time,
per-command execution/queue time, max concurrent commands, advisory reserved mCPU
and MiB, dynamic baseline/headroom/reservations/sample debits, admission reasons,
memory/pressure probe counts and time, and impact file/Git/inspector counters
when available. Raw events and command logs are stored next to the output in
`logs/`, with a unique `run_id` directory per invocation so sweep entries retain
their own files. The console and comparison script show median, range and sample count.

Every unavailable counter has a null value and a reason. Impact counters are
emitted before owner teardown; full wall
time includes it. `--telemetry` adds two scope-validated pressure samples outside
the timed interval and reports that overhead separately. Off by default, this does
not add hidden pressure polling to nominal runs. Event collection remains enabled
and reports its own sink time; compare `--diagnostics off` and `summary`/`trace`
with identical work to estimate diagnostic overhead.

Observed cgroup lifetime memory peaks are labeled as shared-scope high-water
values. The harness does not reset a shared cgroup or call those values workload
peaks. The attributable workload peak remains null unless a separate trustworthy
external measurement is supplied in the QC report. Reservations and wrapper RSS
are never substituted. For dedicated-container runs, record actual peak, swap,
OOM/high events, throttle/PSI deltas and the scope's isolation in the report.

The synthetic matrix checks fractional/odd/large mCPU capacities, parent-scheduler
separation, dynamic versus strict late-allocation admission, sample debit, recovery,
required telemetry loss, physical reserve infeasibility and the two-window CPU
experiment. It labels every record `measurement: synthetic` and does not provide
hardware elapsed time. It cannot stand in for a 128-core or constrained-container
measurement.

Investigate nominal median wall regression above 10% or trustworthy workload peak
increase above 20% against equivalent baseline work. Fix avoidable regressions and
rerun; document measured correctness-required tradeoffs. Increase repeats when
noise overlaps a threshold. Require no incorrect skip, OOM increase, lost output,
exit/timeout misclassification or process leak. Compare strict and dynamic memory
under late allocation and returning external pressure in a disposable container.
Do not induce outside load on a shared machine without permission.

The elastic experiment remains **off by default in 0.6.0**. A recommendation for a
later default needs at least 10% median benefit in two relevant underutilized
scenarios, no more than 5% median regression on representative CPU/mixed work,
no safety regression, measured probe overhead below 2% where observable, and
reproducible multi-host evidence. Report nominal fallback when pressure scope is
unavailable. List every unmeasured hardware/OS/storage matrix row explicitly.

### Default public version comparison

First run `bash bench/default-ab.sh --smoke` to check the harness with a single
Cold and Warm pair. Smoke may use uncommitted harness edits and is not timing
qualification. After review and commit, run `bash bench/default-ab.sh`. It creates an
owned temporary baseline worktree at the pinned 0.5.0 commit, runs three
alternating default public pairs for Force, Cold, Warm and Dirty, and preserves
raw records, per-arm logs and a comparison under `.blitz/bench/default-ab-*`.
The default arms require matching actual child argv, project directory, selected
Mix environment, toolchain and scheduler counts, source-file manifests,
compiled outputs and test receipts. The candidate must also have current exact
current v3 evidence after the measured call; this read-only verification is not timed.
Command resource estimates are recorded as resolved requests, not measurements.
Diagnostic events include monotonic sink-observation timestamps for scheduler
admission/completion intervals, not exact kernel process start/exit times.
The fixture writes an identical small child receipt in both arms; this does not
select configuration or change the command. Explicit pair IDs reject duplicate
or missing samples.

Separate trace records and the ten-project scaling diagnostic are not included
in the wall-time comparison. The fixture is disposable. Do not interpret
unavailable attributable memory as a passing measurement or the 0.5 clean-root
warm shortcut as equivalent safety.

## Representative Linux comparison

Run the dev and heavy pipelines with one command from the Blitz repository.

```bash
bash bench/lean-ab.sh --representative --count 20
```

Add `--smoke` for one paired sample per Cold and Warm pipeline. The full run
provisions the locked tooling and PLTs once, alternates three samples per
scenario and records a separate diagnostic trace. The candidate runs from
the current working tree. Historical arms run exact Git archives under
`.blitz/bench/`. The generated fixture uses a single absolute path outside
the source repositories. Each arm starts from the same provisioned bytes.

The comparison rejects unequal work and reports matched wall-time samples.
Inspect `status.tsv`, `comparison.txt` and the sample JSON in the printed
results directory. The first output includes the exact command for following
`details.log`. The terminal also shows builds, completed fixture projects,
and sample status.

Separate Cold development runs sample process-tree PSS from Linux
`/proc/<pid>/smaps_rollup` about every 25 ms. The report lists the highest
observed sum, process count and missed reads. These samples estimate userspace
memory overlap and can miss short spikes. Timing comparisons use the runs
without the sampler. The driver runs as your regular user.

For a quick current-tree run of the existing work-count scenarios, use
`bash bench/lean-ab.sh --local-smoke`.

### Bounded cold development comparison

```bash
bash bench/lean-ab.sh --cold-only --max-cpu 4
bash bench/lean-ab.sh --cold-only --max-cpu 4 --diagnostics
bash bench/lean-ab.sh --cold-only --max-cpu 4 --pairs 3 --released
```

The focused mode defaults to 10 projects and one candidate/retained pair, with
an explicit numeric CPU ceiling (default: the existing bounded host-derived
ceiling). Use a ceiling within the actual host/cgroup budget; `all` is not
allowed. `--pairs 3` alternates arm order. `--released` adds the pinned 0.5
revision, **instrumented** in its disposable archive with
`bench/released-cpu.patch` to forward runner options and report the actual
scheduler budget. Its revision and patch SHA-256 are recorded in
`revisions.tsv`; no production historical APIs are changed. Fresh is excluded.
The historical refs must exist locally; a source-only ZIP is not sufficient.
Use `--retained-ref be87537` to compare against the pre-fix v3 candidate instead
of the default v2 retained revision. Other refs are not guaranteed compatible.

The driver provisions the same representative fixture once (including the
existing locked dependencies and PLTs to preserve fixture parity), hashes the
provisioned tree, and restores it at the same absolute path for each sample.
`plan.tsv` fixes the required arms, order, pair IDs, scenario, count and CPU
ceiling; `status.tsv` records actual exit status. Each focused report requires
exact child receipts, actual successful results, stable inputs, matching
fixture/scenario and effective CPU budget, and candidate current v3 evidence.
The v1/v2 comparators do not establish v3 safety. Any missing or rejected
required sample fails the command. CPU discovery must agree with actual
scheduler startup; rediscovery invalidates the focused run. Fractional detected
CPU differences between versions may also invalidate a pair. Lower the numeric
ceiling to a common attainable budget and repeat rather than masking a mismatch.

`--diagnostics` runs two additional cold samples after the timing pairs, one per
candidate/retained arm. Trace serialization is outside the invocation timer.
The report shows observed reservation/queue intervals, overlap (union time and
peak concurrent intervals), first/last offsets and cumulative work separately;
these are event-observation intervals, not kernel timings or a computed DAG
critical path. Candidate-specific preparation, inspection handoff/cleanup,
verification, snapshot, publication and synchronous memory probe events are
opt-in. Retained lacks some interval endpoints; unavailable metrics are named
rather than treated as zero. Trace samples never contribute to timing medians.
The command prints the exact log directory and `tail -f` command. Inspect
`comparison.txt`, `plan.tsv`, `status.tsv`, `revisions.tsv`, `host.txt`, sample
JSON and `*.events.ndjson`. A failed pair is not a performance result.

Python-only report regressions:

```bash
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s bench -p 'test_lean_report.py' -v
```


### Development inspector reuse

Add `--reuse-inspector` to the focused cold comparison to let the candidate
reuse one invocation-owned inspector process. Requests waiting for that child
queue before scheduler admission. The historical comparator uses
its own standard configuration. Use this experiment on the generated fixtures.
The normal execution path starts a fresh inspector for each evaluation.

Reused processes reset Mix state between requests and fall back to a fresh
child when cleanup or transport reports a fault. BEAM state such as interned
atoms can survive a reset. This mode assumes project configuration is
independent of preceding evaluations. Inspect the trace's inspector subprocess
and request counts to confirm reuse, and use the untraced pairs for timing.
