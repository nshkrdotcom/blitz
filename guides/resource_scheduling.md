# Resource scheduling

There is one execution model:

```text
command stages -> static predecessors -> resource admission
                -> command workers -> input-ordered results
```

One same-ID predecessor must finish successfully before the next can start.
IDs are independent even across stages. Priority orders ready commands, not
predecessors. A failure blocks that ID; `fail_fast?: true` also stops admitting
new commands, but does not cancel already running work. There is no synthetic
result for a command that never ran. Empty stages remain empty.

CPU uses thousandths of a core. Detection takes the minimum of visible affinity,
online schedulers, available logical processors, cgroup quotas and an explicit
ceiling. A command whose CPU estimate exceeds the whole budget can run alone;
it consumes that whole budget rather than deadlocking. There is no CPU elasticity
or oversubscription policy. Command demand defaults are based on executable and
Mix task, not the workstation. Overrides may lower or increase estimates.

Memory ceiling uses visible physical/cgroup capacity with 15% reserve where
available and an optional explicit ceiling. Admission uses available memory
(also with reserve) minus outstanding declared peak estimates. Linux checks
visible cgroup ancestor limits and accounts for reclaimable inactive file pages.
Unknown required telemetry or lost known telemetry blocks admission. Initially
unavailable optional telemetry permits one worker. On Darwin, live availability
comes from `vm_stat`. No guarantee is made about inaccessible ancestor limits,
external writers, or incorrect demand declarations. Budgets are advisory per
invocation, not shared among independently launched Blitz runs. The deliberately
conservative reservation policy may leave useful resources idle.

`memory_wait_timeout` (default 5000 milliseconds) bounds idle waiting when ready
work cannot fit available memory. Active commands can finish first; demand
above a known total memory ceiling fails without an idle wait.

## Process and output contract

The command worker opens and owns a native OTP port. It streams combined
output and reports the native exit status. If the invocation is abandoned,
the scheduler cancels its BEAM workers and their ports close. Port closure
does not establish that the OS command or its descendants have stopped.
An unexpected worker crash stops further admission and lets active workers
finish. Commands should finish their own work before exiting. Blitz has no
hard command deadline.

Executable lookup uses the command's effective PATH and resolves relative
paths from its working directory. Blitz passes argv and environment directly,
including explicit environment removals.

Live output is optional and line-prefixed by default. An optional output file
retains combined stdout and stderr bytes. The result tail retains 50 lines of
at most 16384 input bytes each, plus a truncation marker. Invalid UTF-8 is
represented safely. Pending output can accumulate when a consumer is blocked.
The retained tail limits the size of the result only.

## Options

`Blitz.run/2` and `Blitz.run!/2` accept `budget: [cpu: number, memory_mib: integer]`,
`memory_wait_timeout`, `fail_fast?`, `announce?`, `emit_output?`, and
`prefix_output?`. Unknown keys are rejected. Workspaces pass these options to the
same scheduler; Impact accepts them under `runner: [...]`.
