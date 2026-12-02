# Resource scheduling

The first command with a given ID is ready immediately. Later commands with
that ID become ready as their predecessors succeed. Blitz considers ready
commands in descending priority, using input order to break ties. If one
command cannot fit, a smaller independent command can still start. All stages
in the run draw on the same CPU and memory budget.

## Estimate the work

| Executable and first argument | CPU | Memory |
| --- | ---: | ---: |
| `mix deps.get`, `mix format` | 1 | 256 MiB |
| `mix credo`, `mix docs` | 1 | 512 MiB |
| `mix dialyzer` | 2 | 1,536 MiB |
| Other `mix` commands | 2 | 768 MiB |
| `elixir`, `erl`, `iex` | 1 | 384 MiB |
| Other executables | 1 | 128 MiB |

For example, set `resources: [cpu: 3, memory_mib: 1536, priority: 10]` on a
heavy command. Each field is optional. Priority defaults to zero. You can read
the resolved values from a `Blitz.Command` struct's `resources` field.
`Blitz.Command.demand!("mix", %{})` gives the executable default.
`Blitz.Command.demand!("mix", ["docs"], %{})` gives the docs estimate.

When an Impact mapper changes the executable or arguments, Blitz recalculates
inferred estimates and preserves explicit overrides. If you want to keep a
value equal to the old inferred default, construct the mapped command with
that override explicitly.

## CPU and memory budgets

CPU capacity is the smallest available limit from online BEAM schedulers,
available logical processors, Linux affinity, visible cgroup quotas and an
explicit CPU ceiling. Blitz accounts in thousandths of a CPU, rounding capacity
down and demand up, with a minimum of one thousandth. A command that requests
more than the entire CPU budget can run alone with its reservation capped at
that budget.

On Linux, Blitz resolves the process's cgroup v1 and v2 memberships against
their mount roots, including namespace-relative root mounts. It checks visible
ancestors and ignores unrelated sibling mounts. For memory it takes the tighter
of host `MemAvailable` and visible cgroup headroom. It deducts reclaimable
`inactive_file` (v1 `total_inactive_file`) from usage where reported. On macOS
it estimates available memory from the free, inactive and speculative page
counts in `vm_stat`. Blitz leaves 15% of detected headroom for other work.

```elixir
Blitz.run!(stages)
Blitz.run!(stages, budget: [cpu: 2])
Blitz.run!(stages, budget: [memory_mib: 2048])
```

For each admission, Blitz subtracts outstanding memory reservations from the
lower of the current headroom and the memory ceiling. As each command finishes,
its reservations become available to other work. Blitz checks memory at
startup, on completion and periodically while work waits. If a command exceeds
the static memory ceiling it fails admission once the scheduler is idle. If
pressure may ease, the idle scheduler waits up to `memory_wait_timeout`
(default 5,000 ms) before reporting a startup error.

When optional readings are unavailable from the outset, Blitz admits one
command at a time. An explicit ceiling still applies. An unlimited cgroup
supplies no finite limit. If a required reading fails, or a previously observed
reading disappears, Blitz blocks new admission.

These estimates govern a single invocation. They impose no per-process RSS
limit or core pinning. Children inherit the caller's affinity and cgroup
constraints. An admitted Mix VM can use several threads even with a CPU
reservation of one. Other Blitz runs have separate budgets. The scheduler
leaves `ERL_FLAGS`, `MAKEFLAGS` and the global environment alone. The caller
chooses shard boundaries, isolates shared resources and decides which results
are reusable.

## Executable lookup and output

The command specifies an executable, a list of arguments, an optional working
directory and environment overrides. Blitz resolves paths containing a
directory against the child's working directory. For a bare name it searches
the child's effective `PATH`. It resolves relative entries there too. An empty
entry stands for the working directory itself. An empty `PATH` searches only
there. Removing `PATH` disables bare-name lookup.

On Unix, Blitz opens an OTP port through a fixed `/bin/sh` exec redirection so
both commands and Mix inspectors receive EOF from `/dev/null`. The executable
and arguments remain separate throughout. The port and shell may normalize the
requested environment, including `PWD`, `IFS`, `PATH` and names outside shell
identifier syntax. Use `{"NAME", nil}` to request removal. Impact hashes the
effective environment before launch normalization. Executable text without a
shebang can fall back to shell interpretation, including through GNU timeout.
Use a native executable or a script with a valid shebang. The stdin behavior
described here applies to Unix.

Announcements include capacity, starts, finishes and progress at ten-second
intervals. Use `announce?: false` to suppress them. Child stdout and stderr
share one stream. Use `prefix_output?: false` to omit labels, or
`emit_output?: false` to suppress streaming. The result retains the last 50
lines. Both display and tail truncate individual lines after 16 KiB. In-flight
port messages and I/O buffers can still exceed those bounds.

A command's `output_path` receives the original combined bytes even in a quiet
run. Relative log paths resolve from the caller's working directory. Give each
overlapping command its own path because opening the log truncates the file.

## Failure and deadlines

`Blitz.run/2` preserves stage and input order in its results. A failed command
blocks later commands with its ID. With `fail_fast?: true`, the scheduler stops
admitting other work after it observes a failure. Already admitted commands
finish. An unexpected worker death stops admission regardless of that option,
since the external command may have survived.

The execution `timeout` defaults to `:infinity`. A positive value is a
per-command deadline in milliseconds. On Unix, finite deadlines require GNU
`timeout` (`gtimeout` on macOS) and an external `kill` executable. Blitz uses
group supervision when those tools are available, even for unlimited runs.
With no group tools, unlimited commands can run through the port.

At a deadline Blitz signals the process group, closes the port and drains
queued output. It distinguishes an observed deadline from a child that exits
with status 124. A blocked output sink can delay BEAM-side deadline handling.
The native watchdog backs it up, but the watchdog's exit status alone cannot
identify which deadline expired. Helper probes and signal attempts are bounded.

If the caller dies, the scheduler kills its workers. Under group supervision a
watcher also attempts to kill a dead worker's external group. Closing a port
alone does not confirm termination. A descendant can escape cleanup by starting
a new group or session. A failed signal gives no assurance that the group
stopped, nor does a normal exit by a leader that left background work running.
Commands that spawn children must handle their lifecycle.
