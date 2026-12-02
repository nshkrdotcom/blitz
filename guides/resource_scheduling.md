# Resource scheduling

Blitz uses one resource admission loop rather than task-family worker counts.
Every command belongs to a stage, and all stages share one budget. A command's
same-id predecessor must succeed before it becomes eligible. Independent work
can overlap regardless of stage number. Ready commands are ordered by descending
priority and then stable input order; the scheduler skips temporarily unfit work
rather than blocking smaller independent jobs behind it.

## Detection and estimates

CPU capacity is the minimum of known online schedulers, available logical
processors, the Linux affinity mask, visible cgroup CPU quotas, and an optional
explicit CPU ceiling. Fractional cgroup quotas and command demands use thousandths of a CPU for
admission; a demand above the total CPU capacity is clamped to that capacity. Linux cgroup discovery resolves the process's memberships and
mount roots (including namespace-relative root mounts while ignoring unrelated
sibling subtree mounts) and examines visible ancestor limits; inaccessible host
ancestors cannot be inferred. On Linux, available memory is based on
`MemAvailable` and visible cgroup memory limits minus conservative effective
usage (deducting reclaimable `inactive_file` / `total_inactive_file` when
reported in `memory.stat`). On macOS, free, inactive and speculative pages from
`vm_stat` provide an estimate. Blitz reserves 15% of detected memory headroom
for non-job activity. A supplied memory ceiling can lower that budget. If optional telemetry is initially unavailable, admission is serial even with
an explicit memory ceiling. The ceiling still limits individual commands. A visible unlimited controller is not itself a memory
limit. Unreadable required telemetry blocks admission.

The default per-command estimates are:

| Executable | CPU reservation | Memory estimate |
| --- | ---: | ---: |
| `mix deps.get`, `mix format` | 1 | 256 MiB |
| `mix credo`, `mix docs` | 1 | 512 MiB |
| `mix dialyzer` | 2 | 1,536 MiB |
| Other `mix` commands | 2 | 768 MiB |
| `elixir`, `erl`, `iex` | 1 | 384 MiB |
| Other | 1 | 128 MiB |

These are workload defaults, not measured RSS or host-specific counts. Set
`resources: [cpu: n, memory_mib: m, priority: p]` for known heavier tasks.
`Command.resources` exposes the resolved map. `Command.demand!/2` resolves
executable defaults; the three-argument form also uses argv. Command mappers
recalculate inferred defaults while preserving explicit overrides. To pin a
value equal to an inferred estimate when changing argv, construct the mapped
command with that explicit resource override.
A CPU request larger than the machine is clamped to available CPU capacity so
single heavy commands still run on small hosts. Reservations are returned on
completion. Memory admission checks both remaining estimated reservations and
currently observed headroom, subtracting outstanding peak reservations.
Admission is checked on start, completion and bounded pending-work polls.
`memory_wait_timeout` defaults to 5,000 milliseconds for an idle scheduler with
transient insufficient memory. Initially unknown optional telemetry permits one
command at a time; lost required telemetry blocks new admission. A job that cannot fit
when nothing is running reports an admission error rather than hanging or
silently exceeding the budget.

```elixir
Blitz.run!(stages)                             # normal automatic policy
Blitz.run!(stages, budget: [cpu: 2])           # deliberate CPU ceiling
Blitz.run!(stages, budget: [memory_mib: 2048]) # deliberate memory ceiling
```

CPU and memory reservations are **advisory admission budgets**, not kernel CPU
partitions or hard RSS limits. Admitted commands inherit the caller's existing
OS affinity and cgroup constraints, and the OS kernel schedules their runnable
threads across all permitted CPUs without artificial core stranding. The
scheduler does not pin children with `taskset` and does not read or rewrite
callers' `ERL_FLAGS`, `MAKEFLAGS`, or global environment. An explicit
`budget: [cpu: n]` limits total admitted CPU weight, not a child VM's internal
thread count. Independently launched Blitz runs have independent budgets, and
independent project IDs in `Blitz.MixWorkspace` pipelines must be safe to
overlap (they do not share a global stage barrier).

## Failure and deadlines

`Blitz.run/2` returns grouped results even when some commands fail. A failed
command blocks its later same-id stages. `fail_fast?: true` also prevents any
new independent commands from launching; already active commands finish. Result
ordering is input ordering, not completion ordering. No result is synthesized as
a successful result for a blocked command.

`timeout: milliseconds` applies per executing command. Finite deadlines require
GNU `timeout` (`gtimeout` on macOS) and an external `kill` executable. The runner uses a
process group and monitors the worker, distinguishing its own deadline from a
real nonzero child exit, including 124. It signals the group on timeout. If the caller dies, the scheduler stops
its workers. With group supervision a separate watcher also signals the group
when its worker dies.
The native watchdog is a backstop for blocked output; its terminal status
alone cannot unambiguously identify deadline expiration. A normal leader exit
is not proof that all background descendants stopped. Programs that create
separate sessions or process groups can escape group cleanup. Do not use Blitz
as a sandbox or service supervisor; ordinary build/test commands should finish
their own subprocesses. Without the optional GNU tools, unlimited commands
execute through an OTP port without the GNU timeout wrapper. Closing that port is not a guarantee
of OS-process termination. On Unix both commands and Mix inspectors start
with stdin redirected to `/dev/null` by a fixed `/bin/sh` exec redirection;
argv is passed as separate arguments, never interpolated into shell code.
This is a POSIX-host contract, not a verified Windows EOF guarantee.

Blitz resolves a relative executable path against the command’s working
directory. For a bare name it searches the effective `PATH`, resolving relative
entries there as well. A command environment entry of `{"NAME", nil}` requests
removal. Blitz passes environment overrides and removals to the port. The port and
system shell can normalize the resulting environment, including special
variables such as `PWD` and `IFS` and names that are not shell identifiers.
Blitz uses an empty requested `PATH` to search the working directory and a
removed `PATH` to disable unqualified executable lookup. This does not
guarantee that the launched process receives an empty or absent `PATH`.
Evidence identity includes the effective environment before launch
normalization.

Executable text without a shebang may be interpreted as shell code instead
of producing a native executable-format error. GNU timeout can also perform
executable-format fallback. Supply OS-supported executables or scripts with
valid shebangs; do not rely on exact native `execve` semantics.

An unexpected worker death stops new admission for
the invocation because its external workload may have survived.

Blitz prints machine capacity, labeled starts and finishes, and elapsed progress
at ten-second intervals. Quiet options disable the corresponding output; an
optional per-command file retains original combined stdout/stderr bytes. The result tail
retains the last 50 lines. Both streamed and retained lines truncate after
16 KiB. Relative log paths resolve from the caller’s working directory. This
bounds retained diagnostics, not all in-flight port messages or IO buffers.
Use a distinct output path for each overlapping command; shared paths are not
coordinated. A blocked output sink can delay BEAM-side deadline handling;
queued output is drained after termination, but this is not an I/O deadline.
Optional GNU tool probes and signaling attempts are bounded; a failed signal
is not proof of external process termination. Resource telemetry describes
visible host/cgroup limits, not hidden ancestors or enforced per-job quotas.

## Performance and scope

Automatic sizing and admission are not a learned scheduler. No historical
telemetry service, persistent timing database, dynamic process-tree resizing,
or automatic test-shard generation is introduced. Priority is an explicit hint;
Blitz cannot know that two commands repeat the same expensive work. Consumers
must decide isolation, shard composition, cache validity and task semantics.
Measure end-to-end time and peak memory on actual workloads before claiming a
speedup. Avoid manually stacking independent job caps in each consumer.
