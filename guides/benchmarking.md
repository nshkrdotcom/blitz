# Benchmarking

## Recorded v0.6.0 comparison

- Baseline: v0.5.0, 42394bd21764d507253a57b7815bc6df2a547053.
- Candidate: b1406baee572fd6f20990b8f95b1c303362df5f8.
- Host: Linux 6.18.58.1-microsoft-standard-WSL2, x86_64, 24 available CPUs.
- Elixir 1.20.5, OTP 29.1.2, four BEAM schedulers.
- BEAM options: +S 4:4 +SDcpu 2 +SDio 2.
- Ordinary Port execution without GNU group supervision.
- Seven alternating matched pairs and one excluded warmup per arm/scenario.
- 98 accepted runs, 14 excluded warmups and 15 operation comparisons; memory sampling disabled.

Both revisions were compiled before measurement. Each sample used fresh
fixture state. The raw workloads execute 100 real printf commands and verify
their results. The ordinary workloads compile three projects, two sharing
a local path dependency. Explicit-budget runs use CPU 2 and 2048 MiB,
with runner announcements and child streaming disabled. The acquisition timer
includes fetching a pinned local Git dependency and compiling the project
and dependency.
Impact verifies actual compile markers and selected/skipped counts across
cold, warm, dirty, forced and return-to-A states (3/0, 0/3, 2/1, 3/0, 0/3).
Restoration of A's source and build outputs is outside the phase timer.
The dynamic variant computes the independent project's version using
Enum.join/2, requiring isolated project inspection in v0.6.0.

The workloads perform equivalent observed compile work, but the revisions
provide different evidence-verification guarantees. v0.5.0's clean-manifest
shortcut does not perform the candidate's fresh state verification. The
additional Impact latency must not be hidden or attributed entirely to
scheduler overhead.

### Whole-process measurements

These medians include VM startup and the complete workload driver.
Each Impact process includes all five phases and the restoration between
phases. CPU time sums user and system time for reaped children.

| Scenario | v0.5.0 wall | v0.6.0 wall | v0.5.0 CPU | v0.6.0 CPU |
| --- | ---: | ---: | ---: | ---: |
| 100 commands, default | 0.515 s | 0.465 s | 0.932 s | 0.950 s |
| 100 commands, explicit budget | 0.565 s | 0.515 s | 0.892 s | 0.901 s |
| Ordinary workspace, default | 1.167 s | 1.168 s | 0.828 s | 0.858 s |
| Ordinary workspace, explicit budget | 1.569 s | 1.568 s | 0.851 s | 0.854 s |
| Pinned Git acquisition | 1.117 s | 1.118 s | 0.833 s | 0.852 s |
| Literal Impact | 2.521 s | 2.621 s | 1.125 s | 1.392 s |
| Dynamic Impact | 2.571 s | 5.780 s | 1.165 s | 1.493 s |

### Reproduce the recorded comparison

The Git repository contains the exact measured driver
(bench/real_work_driver.exs), comparison script (bench/compare.py),
neutral measurement harness (bench/measure.py) and individual phase
samples (bench/results/0.6.0.json).

Use a checkout containing these files and both measured commits.
Select the same installed asdf toolchain and use a PATH without the
optional GNU group-supervision tools. The following uses the
workstation's separately named gnutimeout watchdog.

```bash
set -euo pipefail
repo=$(git rev-parse --show-toplevel)
mkdir -p /tmp/blitz
work=$(mktemp -d /tmp/blitz/reproduce.XXXXXX)
watch=$(command -v gnutimeout)
old=42394bd21764d507253a57b7815bc6df2a547053
new=b1406baee572fd6f20990b8f95b1c303362df5f8

unset MIX_ENV MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH
unset MIX_EXS MIX_TARGET MIX_DEBUG MIX_TEST_PARTITION
unset ERL_FLAGS ERL_AFLAGS ERL_ZFLAGS

export ASDF_ELIXIR_VERSION=1.20.5-otp-29
export ASDF_ERLANG_VERSION=29.1.2
export ELIXIR_ERL_OPTIONS="+S 4:4 +SDcpu 2 +SDio 2"
export MIX_ENV=prod GIT_ALLOW_PROTOCOL=file GIT_TERMINAL_PROMPT=0

cp "$repo/bench/real_work_driver.exs" "$work/driver.exs"
cp "$repo/bench/compare.py" "$repo/bench/measure.py" "$work/"

mkdir "$work/release" "$work/candidate"
git -C "$repo" archive "$old" | tar -x -C "$work/release"
git -C "$repo" archive "$new" | tar -x -C "$work/candidate"

for arm in release candidate; do
    (cd "$work/$arm" && "$watch" --kill-after=5s 120s mix compile --warnings-as-errors)
done

python3 -u "$work/compare.py" "$work" "$old" "$new"
```


The script constructs disposable fixtures, seeds the acquisition lockfile
outside measured samples, validates work, and writes individual JSON/log
pairs and summary.json. It uses only the Python standard library and
existing native tools. It is benchmark tooling, not a Blitz runtime dependency.
Keep the generated evidence directory; do not substitute results from a
different revision or measurement interval.

## General measurement method

Measure on the same native workstation with the same installed asdf-selected
Elixir/OTP combination, workload, inputs, effective environment and output
options. Compile dependencies before timed runs. Keep disposable fixture trees
and evidence state separate from the checkout. Do not provision Docker images or
install toolchains automatically.

Run raw no-op and real Mix command workloads, ordinary workspace runs, and
Impact cold (empty evidence), warm (exact historical evidence), dirty (specific
input change) and forced work. Include return to a previously passed source
state and unchanged clean pipelines; check automatic acquisition and granular
invalidation with real workspace fixtures. Confirm actual executed IDs and skip decisions;
missing or unknown inputs must execute. Count actual equivalent work, not plans
or fabricated results. Benchmark acquisition separately and only compare equal
materialization work. Compare default admission and matched explicit budgets /
per-command estimates. Add scenarios for memory pressure or verbose output when
they matter to the workload. Verify failures and skips separately from timing.

Use paired alternating order, multiple independent repetitions, wall time,
process CPU time and separately sampled process-tree memory. Preserve individual
measurements, commands, proof and host conditions. Compare against the released
implementation, not only the immediately previous development revision. See
`bench/README.md` for a neutral external measurement harness; keep both
`workload.exs` and its sibling `workload_runner.exs` together. Default workspace
fixtures reject explicit runner options; explicit planning applies options to
execution, not `plan/3`, and defaults to fail-fast. Record which mode is used.
Run correctness
qualification first; no performance claim is established by static source review.
In Impact comparisons include a real dynamic Mix workspace as well as literal
project definitions. For one unchanged, evidence-enabled command, expect one
observation for a normal warm skip, two for a cold execution or immediately
admitted dirty execution, and a fresh pre-execution observation if admission
was delayed. A rejected clean manifest may add an earlier partial verification.
Count actual discovery launches and materialization reads on shared dependency
graphs, and check the shared initial planning budget with multiple dynamic
projects. Verify default ordinary planning never launches dynamic inspectors;
measure explicitly inspected preflight separately. Measure automatic pruning
in dirty/mutating runs and verify it is not added to ordinary exact warm reads.
For an owned store with many shared references, count state-file reads during
pruning separately from manifest and baseline reads; the state scan should not
scale with the number of those references. Include mixed reader/writer stages
and exclusive retries in correctness checks. Compare identical workload
semantics when exercising the optional
inherited-environment scope. Keep memory admission conservative when telemetry
is uncertain; measure idle waits and utilization rather than relaxing safety
simply to obtain a better benchmark.

Use identical null-input and watchdog policy in both measured arms. Retain
raw per-run JSON/logs, exact command and work/skip assertions, toolchain and
fixture identity. Treat a harness timeout, different effective environment or
unsupported released option as a failed comparison, not a speed result.
