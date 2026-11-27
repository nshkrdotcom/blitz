# Resource scheduling

Blitz 0.5.0 replaces task-family worker counts with one resource admission loop.
Every command belongs to a stage, and all stages share one budget. A command's
same-id predecessor must succeed before it becomes eligible. Independent work
can overlap regardless of stage number. Ready commands are ordered by descending
priority and then stable input order; the scheduler skips temporarily unfit work
rather than blocking smaller independent jobs behind it.

## Detection and estimates

CPU capacity is the minimum of known online schedulers, available logical
processors, the Linux affinity mask, visible cgroup CPU quotas, and an optional
explicit CPU ceiling. Fractional cgroup quotas round down to whole CPUs with a
one-CPU minimum. Linux cgroup discovery resolves the process's memberships and
mount roots and examines visible ancestor limits; inaccessible host ancestors
cannot be inferred. On Linux, available memory is based on `MemAvailable` and
visible cgroup memory limit minus usage. On macOS, free, inactive and speculative
pages from `vm_stat` provide an estimate. Blitz reserves 15% of detected memory
headroom for non-job activity. A supplied memory ceiling can lower that budget;
if detection is unavailable, an explicit ceiling is a caller-provided estimate,
otherwise admission is serial.

The default per-command estimates are:

| Executable | CPU reservation | Memory estimate |
| --- | ---: | ---: |
| `mix` | 2 | 768 MiB |
| `elixir`, `erl`, `iex` | 1 | 384 MiB |
| Other | 1 | 128 MiB |

These are workload defaults, not measured RSS or host-specific counts. Set
`resources: [cpu: n, memory_mib: m, priority: p]` for known heavier tasks.
A CPU request larger than the machine is clamped to available CPU capacity.
When few independent command chains remain, a newly admitted command receives
at least its fair share of otherwise available CPUs, up to the total budget.
Reservations are returned on completion; running masks are not resized.
Memory admission checks both remaining estimated reservations and currently
observed headroom. A job that cannot fit when nothing is running reports an
admission error rather than hanging or silently exceeding the budget.

```elixir
Blitz.run!(stages)                             # normal automatic policy
Blitz.run!(stages, budget: [cpu: 2])           # deliberate CPU ceiling
Blitz.run!(stages, budget: [memory_mib: 2048]) # deliberate memory ceiling
```

On Linux with `taskset`, disjoint masks are assigned at launch and inherited by
ordinary descendants, including nested Mix and native compiler processes. The
scheduler does not read or rewrite callers' `ERL_FLAGS`, `MAKEFLAGS`, or global
environment. On hosts without affinity tooling, CPU reservations regulate launch
admission but the OS may schedule a child on more CPUs. A mask is not a thread
count limit, hard memory limit, or security boundary. Independently launched
Blitz runs have independent budgets; child processes that explicitly change
affinity or detach are outside this contract.

## Failure and deadlines

`Blitz.run/2` returns grouped results even when some commands fail. A failed
command blocks its later same-id stages. `fail_fast?: true` also prevents any
new independent commands from launching; already active commands finish. Result
ordering is input ordering, not completion ordering. No result is synthesized as
a successful result for a blocked command.

`timeout: milliseconds` applies per executing command. Finite deadlines require
GNU `timeout` and `kill` (on macOS, `gtimeout` from coreutils). The runner uses a
process group and monitors the worker, distinguishing its own deadline from a
real nonzero child exit, including 124. It terminates that group on timeout.
Programs that create separate sessions or process groups can escape group
cleanup; do not use Blitz as a sandbox or service supervisor. Ordinary
noninteractive build/test commands should not daemonize. Other hosts may run
without a deadline, with weaker descendant cleanup.

Blitz prints machine capacity, labeled starts and finishes, and elapsed progress
at ten-second intervals. Quiet options disable the corresponding output; an
optional per-command file retains original combined stdout/stderr bytes. Memory
output retains the last 50 lines and truncates overlong individual lines.

## Performance and scope

Automatic sizing and admission are not a learned scheduler. No historical
telemetry service, persistent timing database, dynamic process-tree resizing,
or automatic test-shard generation is introduced. Priority is an explicit hint;
Blitz cannot know that two commands repeat the same expensive work. Consumers
must decide isolation, shard composition, cache validity and task semantics.
Measure end-to-end time and peak memory on actual workloads before claiming a
speedup. Avoid manually stacking independent job caps in each consumer.
