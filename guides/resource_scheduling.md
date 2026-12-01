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
above a known total memory ceiling fails without an idle wait. `timeout` is a
per-command execution deadline (default `:infinity`), not an invocation limit
and not a budget-wait timeout. Both are explicit options; no environment knobs.

## Process and output contract

A single registered guardian owns each command's port. GNU timeout creates the
process group; the guardian observes worker, coordinator and invocation owner,
and kills the group at completion, cancellation or deadline. A real command exit
124 is an exit, not a timeout. Native GNU `timeout` and `kill` are mandatory for
actual commands, even with no finite deadline. Detached sessions or processes
that deliberately leave the group are not contained. Hard termination of the
entire BEAM/host, OS denial of signals, and OS process-ID reuse are outside an
in-process guarantee. Rapid launch/exit and cleanup races require native stress
qualification. The safety wrapper and group cleanup have nonzero cost.

The command's argv is passed as separate arguments, not interpolated into a
shell command. Relative executables and relative PATH entries resolve from
`cd`; an explicit PATH override is used. Environment entries are passed through
native port options. No Mix executable rewrite occurs. The caller controls
whether to invoke a shell. Executable discovery and file checks do not provide
an adversarial filesystem sandbox.

Live output is optional, line-prefixed by default; complete combined bytes may
be written to `output_path` (relative paths resolve in the caller's directory).
Tail retention is 50 lines of at most 16384 input bytes per line, plus a truncation
marker. Invalid UTF-8 is represented safely. A guardian can kill a group even
while its output consumer blocks. Result delivery still requires the consumer
to drain. Bounded retained tails do not imply a hard bound on VM mailboxes or
OS buffering during a high-volume blocked stream.

## Options

`Blitz.run/2` and `Blitz.run!/2` accept `budget: [cpu: number, memory_mib: integer]`,
`timeout`, `memory_wait_timeout`, `fail_fast?`, `announce?`, `emit_output?`, and
`prefix_output?`. Unknown keys are rejected. Workspaces pass these options to the
same scheduler; Impact accepts them under `runner: [...]`.
