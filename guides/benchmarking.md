# Benchmarking

The [README](../README.md#performance-compared-with-v050) reports times for
operations inside a running VM. This guide describes what each operation did,
how the driver checked the work and how much time the whole process consumed.

## The v0.6.0 comparison

The baseline was v0.5.0 (`42394bd21764d507253a57b7815bc6df2a547053`).
The measured candidate was `b1406baee572fd6f20990b8f95b1c303362df5f8`,
with the same product code as the release candidate. Both ran on Linux
6.18.58.1-microsoft-standard-WSL2, x86_64, with 24 available CPUs, Elixir
1.20.5 and OTP 29.1.2. BEAM options were `+S 4:4 +SDcpu 2 +SDio 2`. Both
used ordinary Port execution without GNU group supervision.

Both revisions were compiled before sampling. For each of seven scenarios,
the driver excluded one warmup per revision and measured seven pairs,
alternating which revision ran first. It accepted all 98 measured runs.
There were 14 excluded warmups and 15 operation comparisons because each
Impact run measured five phases. Memory sampling was disabled.

- **Raw commands.** A batch launches `/usr/bin/printf` 100 times. The driver
  checks every exit code and output tail. The default run uses the runner's
  usual output settings. The explicit-budget run disables announcements and
  streaming and sets a ceiling of 2 CPUs and 2,048 MiB.
- **Ordinary workspace.** Three projects compile, two of which depend on a
  shared local project. The default scenario uses the workspace API. The
  explicit-budget scenario times planning and then execution with the same
  ceilings and output settings as the raw budget run.
- **Pinned acquisition.** A project starts with a lockfile and no checkout.
  The operation includes fetching a local Git dependency and compiling the
  dependency and its consumer. The driver checks the revision and compiled
  output.
- **Impact.** Each sample starts with a fresh workspace. The driver checks
  which projects actually compile in each phase as well as their reported
  counts. The literal and dynamic fixtures differ in one project, which
  computes its version with `Enum.join/2` in the dynamic fixture.

| Impact phase | Fixture state | Compiled / skipped |
| --- | --- | ---: |
| Cold | No passing evidence | 3 / 0 |
| Warm | Clean rerun | 0 / 3 |
| Dirty | Shared dependency source edited | 2 / 1 |
| Forced | Same dirty tree, force enabled | 3 / 0 |
| A-B-A | Original source and saved build outputs restored | 0 / 3 |

Restoring the source and build outputs happens outside the phase timer.
Both revisions perform the same observed compiles. The candidate also
verifies the inputs and passes behind a clean manifest, and starts fresh
inspectors for dynamic configuration. Those costs are included even when
no compiler runs.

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

Use a Git checkout containing both measured revisions and the committed
harness. The package omits the benchmark tools. In the checkout,
`bench/results/0.6.0.json` contains the phase samples and process medians.
`bench/real_work_driver.exs` times operations, `bench/measure.py` measures
the outer process and `bench/compare.py` constructs fixtures and checks
the results.

For the recorded environment you need the indicated native asdf toolchains,
Git, Python 3 and a Linux path on which Blitz does not detect GNU group
supervision. The example uses the workstation’s separately named
`gnutimeout` as an external compilation watchdog. Its absolute path may be
set in `watch` on another host. Run the block in Bash.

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


The script seeds the Git lockfile outside the measured runs. It writes
`summary.json` and individual JSON/log pairs under the new work directory.
Check that all seven scenarios have seven valid pairs, including
`impact_dynamic`. A failed dynamic comparison can be recorded as invalid
even when the script exits successfully.

## Measuring another workload

First establish what work each revision should perform. Use actual command
IDs, compile markers, checked-out revisions, artifacts and skips to verify
it. Include raw commands and a real Mix workload, then separate ordinary
planning, acquisition and Impact verification. For a consumer using Impact,
compare cold, warm, dirty, forced and historical runs, with both literal and
dynamic configuration where applicable. Measure explicitly inspected ordinary
preflight separately from default planning.

Keep the machine, installed toolchains, effective environment, command
arguments, budgets and output settings comparable between revisions. Use the
same null stdin and watchdog policy. Prepare disposable fixtures outside the
timed trees. Repeated pairs in alternating order help expose run-to-run
variation. Retain individual measurements, toolchain and fixture identities,
commands and proof of work alongside the medians. A timeout or unsupported
option invalidates a comparison.

The repository's `bench/README.md` describes a general-purpose fixture driver.
Keep `workload.exs` beside `workload_runner.exs`. Its default workspace mode
rejects explicit runner options. Its explicit planning mode times `plan/3`
and then `Blitz.run!/2` with fail-fast enabled by default. Runner options in
that mode apply only to execution. Include VM startup for end-to-end CLI
comparisons and record process CPU separately. Sample process-tree memory
in separate runs because sampling changes wall time and can miss short-lived
or reparented processes.

When investigating Impact overhead, measure discovery and evidence checks
against a concrete change. A normal warm skip checks a command once. A cold
execution or immediately admitted dirty command needs a before and an after
observation to publish a pass. An admission wait discards the ready
observation, and a rejected manifest can add a partial check. Count inspection
launches and materialization reads across shared dependencies. Exercise the
shared initial deadline with multiple dynamic projects.

Measure pruning after recorded work and separately on a warm run. Under the
prune lock, state-file reads should scale with the number of candidate states,
even when many manifests and baseline entries reference the same passes.
Check mixed reader/writer stages and exclusive retries for correctness before
timing them. Match environment input scopes between revisions. If memory
pressure matters, record idle waits and utilization under the same admission
policy. Verbose workloads should use the same volume and destination of
output in both arms.
