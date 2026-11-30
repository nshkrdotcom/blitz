# Resource scheduling

Blitz 0.6.0 uses one scheduler for every stage, workspace task, prerequisite and
internal impact preparation/verification. Same-ID successors wait for success
(or an internally validated skip). Independent read-only chains overlap across
stages. Ready work uses descending priority, then stable input order, with
first-fit backfill. There is no fixed worker pool or task-family cap.

## CPU capacity and workload estimates

The authoritative unit is integer **millicpus**: 1 CPU = 1000 mCPU. OS logical
processors, inherited Linux affinity and every visible finite ancestor cgroup
quota constrain allowed CPU. Positive quota/period is converted with
`max(1, floor(quota * 1000 / period))`. A 1.9-CPU quota therefore supplies 1900
mCPU. Parent BEAM `+S` is not an OS child capacity limit. Detection selects the
first valid positive logical-processor available/online/total count, with parent
schedulers only a final fallback if neither an OS count nor affinity is known.

`nominal = min(detected_allowed_mcpu, explicit_cpu_mcpu)` with an absent ceiling
omitted. Each command's effective demand is
`min(declared_cpu * 1000, nominal)`, so a wide command can execute on a fractional
host. Public resource estimates and `budget: [cpu: N]` remain positive whole
integers. Resource discovery returns CPU capacity only in `cpu_millicpus`.
Bounded observation pools derive whole-worker counts locally, allowing one
worker on a fractional CPU. An explicit ceiling controls admitted weight,
not the number of child VM scheduler threads.

Default priors depend on actual executable and argv:

| Command | CPU | MiB |
| --- | ---: | ---: |
| `mix deps.get`, `mix format` | 1 | 256 |
| `mix credo`, `mix docs` | 1 | 512 |
| `mix compile`, `mix test`, other/unknown Mix task | 2 | 768 |
| `mix dialyzer` | 2 | 1536 |
| `elixir`, `erl`, `iex` | 1 | 384 |
| Other executable, including an opaque wrapper | 1 | 128 |

These are initial estimates, not measured peaks. Complex wrappers/aliases should
supply truthful workload estimates. Partial `resources` override only their
specified keys; inferred values recalculate after executable/argv mapping.
Priority defaults to zero. No host-dependent multiplier or automatic Dialyzer
priority is applied. Re-normalizing a command preserves explicit overrides;
struct resource updates that differ from prior resolved values become explicit.

## Memory capacity, headroom and reservations

All memory arithmetic uses MiB, with physical bounds derived from exact bytes.

| Symbol | Meaning |
| --- | --- |
| `P_bytes` | Minimum known host physical bytes and visible finite hard cgroup limits |
| `P` | `floor(P_bytes / 1_048_576)` |
| `U` | `floor(P_bytes * 85 / (100 * 1_048_576))` |
| `E` | Optional explicit memory ceiling |
| `H` | Fresh available headroom after the 15% reserve |
| `B` | Dynamic headroom baseline |
| `R` | Sum of active full peak reservations |
| `D` | Sum of launches charged against the exact current observation |

Linux raw availability takes the minimum of valid `MemAvailable` and every
required visible cgroup headroom. Effective usage discounts at most the observed
`inactive_file` (v1 `total_inactive_file`) cache:
`max(0, limit - max(0, usage - min(usage, inactive_file)))`.
A finite v2 `memory.high` additionally bounds headroom, but not hard physical
capacity. Known zero limits remain zero. If a required finite controller's usage
cannot be read, the sample is unknown, not unlimited. macOS uses free, inactive
and speculative `vm_stat` pages; purgeable pages are not counted again. Unknown
platforms get no invented memory number.

The reserve is applied once to aggregate raw availability:
`H = floor(raw_available_bytes * 85 / (100 * 1_048_576))`.
This is a reserve on *available* memory, not installed memory. Discovery
returns `initial_sample` with tagged status and, when known, `headroom_mib`.
Preflight and planning bound known headroom by explicit and usable physical
ceilings. Unknown headroom never becomes a successful observation merely
because an explicit ceiling is present; file-only planning uses one worker.
The live scheduler uses the same discovery observation for initial admission
when it is still current and valid. Later observations refresh the scope,
limits and headroom together, using the tightest visible limit on shared
cgroup usage. Required telemetry loss still prevents new admissions.

On the first valid observation, or a fresh observation with no active work,
`B = H`. While active work remains, each genuinely fresh observation updates
`B = max(B, H)`, clamped to known `U`. On each new observation, `D = 0`. Reusing
an observation across passes retains its debit, even if an authorized command
has since exited. Every launch adds its full memory estimate to both `R` and
`D`; only completion/cancellation releases `R`. When active work drains, a fresh
observation is required before resetting the baseline or launching again.

Normal admission uses known bounds only:

```text
available_mib = max(0, min(B - R, E - R, U - R, H - D))
```

This avoids routinely charging observed pages a second time against fresh
headroom while retaining outstanding estimated commitments. It cannot predict
late allocations or distinguish a workload phase change from external memory
release. It is advisory, not proof that every future peak fits.

An observed increment in relevant memory `high`, `oom`, `oom_kill` events, memory
PSI `some` above 1%, or positive `full` stall delta activates the stricter bound:

```text
available_mib = max(0, min(B - R, E - R, U - R, H - D, H - R))
```

Pressure clears only on fresh healthy observations of the signal. Losing a
previously adverse signal does not clear it. Optional PSI absence does not stop
normal admission with valid memory headroom; required usage/scope telemetry loss
does. No elapsed warm-up expiry, process RSS reconciliation or wrapper-RSS
estimate is used.

## Feasibility and retries

| Situation | Behavior |
| --- | --- |
| Estimate exceeds `E` | Immediate startup error, `:explicit_memory_ceiling` |
| Estimate exceeds known `P`, or exceeds `U` under live headroom policy | Immediate startup error, `:estimated_memory_infeasible` |
| Fresh headroom is temporarily insufficient | Retry and allow active work to finish |
| Telemetry unsupported from the start, explicit `E` | Admit against `E-R` and known `P-R`; no elasticity |
| Telemetry unsupported from the start, no `E` | At most one active item, respecting known `P` |
| Previously valid or required telemetry becomes unavailable | Hold new admissions, retry; do not use stale headroom |
| Valid telemetry recovers | Refresh the baseline/debits and resume admission |

The raw/usable feasibility distinction matters: a 1536 MiB estimate on a known
1700 MiB host exceeds the reserve-adjusted maximum and fails promptly with live
headroom policy. Lowering the budget cannot make it fit. Increase available
capacity, or correct an estimate only when actual workload demand supports that
correction. Blitz does not silently clamp memory requests, including defaults.
An estimate-based refusal is not proof that the program could never run.

Retries use monotonic time at 250, 500, 1000, then at most 2000 ms intervals.
Completion and readiness trigger reevaluation. One run-wide
`memory_wait_timeout` defaults to 15,000 ms and counts only actual waiting with
no active command/preparation. Execution, inspection and waits while active
jobs run do not spend it. Starting another job does not reset spent allowance.
Zero means no empty-active wait. Expiry produces `:memory_headroom_timeout` or
`:memory_telemetry_timeout`; `failure_kind` remains `:startup_error`.
Collect-all considers other ready chains without granting each a new allowance.
Fail-fast stops after its first deterministic failure.

A completed child releases its reservation before impact verification. Local
preparation/verification jobs reserve 1 CPU (clamped) and 64 MiB. When they
can inspect inline, they reserve 448 MiB, including the fresh inspector's
384 MiB. Separately admitted inspectors reserve 1 CPU and 384 MiB. Each
inspector exits and is physically cleaned up before its observation is
published. Duplicate consumers wait for one correlated result without
holding reservations. Independent observations
can overlap; conflicting writers and readers remain ordered by the invocation
owner. Infeasible inspection returns unknown rather than bypassing admission.
Heartbeats do not trigger memory probes.
Sample reuse is bounded to 100 ms on Linux and 250 ms on macOS, retaining the
same observation debit. Draining active work or retrying a blocked admission
requires a fresh observation.

## Experimental CPU elasticity

`elastic_cpu?: false` is the 0.6.0 default on every platform. Opting in does not
change memory policy, child executables, flags, affinity or thread counts.
The experiment is Linux-only, with scope-validated telemetry:

- Host aggregate `/proc/stat` is usable only with full visible/online affinity
  and no finite cgroup CPU quota. Busy time excludes idle and iowait and avoids
  double-counting guest fields.
- A cgroup v2 scope must cover the effective capacity and workload, including
  binding ancestors and matching cpuset/affinity. CPU usage, throttling,
  matching CPU/memory/I/O PSI and relevant memory events must be readable.
- CPU PSI requires `some`, never `full`. Memory and I/O require both.
  Missing, reset, stale or inconsistent counters disable credit. V1, macOS,
  unsupported hosts and unresolved scope use nominal admission.

A sample interval is at least 1000 ms and the latest sample must be no more than
2000 ms old. Two consecutive valid intervals (three samples) since the latest
launch must satisfy CPU busy `<70%`, CPU `some <=5%`, memory `some <=1%`, I/O
`some <=5%`, zero memory/I/O full stall delta and zero throttle/high/OOM deltas.
Samples use cumulative counter deltas over increasing monotonic timestamps.

When nominal CPU blocks a memory-fitting ready candidate, including a case with
positive but insufficient free CPU, at most **one** extra candidate may launch
if total weight stays within `floor(nominal * 3 / 2)`. Every launch resets
confirmation, including nominal launches. No saved credit or burst reuse.
There must be actual active work, no explicit CPU ceiling, no degraded/adverse
memory, and fresh confirmation. New pressure stops extra launches immediately;
active children finish normally and their released weight restores nominal
accounting. CPU/I/O sampling runs only when the experiment could help.

For example, 2000 nominal mCPU can admit three 1000-weight jobs after confirmation.
A 1000 nominal host cannot admit a second 1000-weight job; nor can a 2000 nominal
host admit a second 2000-weight job. The envelope is an absolute experimental
limit, not another clamp for individual demands. It remains off regardless of
unmeasured expectations; see [Measuring Blitz](benchmarking.md).

## Execution, output and diagnostics

The original executable and argv are preserved. No implicit Mix-to-Elixir
rewrite, `+S`, busy-wait flags, environment-backed sizing or global environment
mutation occurs. Explicit task `color: true` adds `--color` only without an
explicit color flag. Emitted ANSI bytes survive logs and result tails.

`timeout: positive_ms | :infinity` starts when the child executes, separately
from queue/inspection time. Finite deadlines require GNU `timeout` and `kill`
(`gtimeout` on macOS). Process groups and owner/worker monitoring clean up normal
descendants. Exit 124 from the child remains an ordinary exit; Blitz's deadline
is a distinct timeout failure. Detached sessions/process groups can escape
cleanup. Unsupported platforms without group tools have weaker descendant
cleanup and cannot request a finite deadline. This is not a sandbox.

`diagnostics: :off | :summary | :trace` is independent of `announce?` and
`emit_output?`. Summary prints capacity and aggregate outcome/reservation/wait
counts; trace adds bounded transition messages. Events report admission reasons,
queue time, `B/D/H/R`, degradation/recovery and elastic confirmation without
printing environment values. Reservations are labeled advisory, never measured
peaks. Start/finish/ten-second heartbeat messages remain controlled by
`announce?`; prefixed output uses one synchronous write per completed line.
Durable logs preserve raw bytes, while bounded tails display invalid UTF-8 safely.

Independent Blitz invocations have independent budgets. Only store writes
coordinate across processes; there is no cross-run host scheduler, automatic
sharding, arbitrary public DAG/lock API or persisted resource learning.
