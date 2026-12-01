# Native benchmark harness

`measure.py` measures a supplied native command, without knowing which revision
it is running. It writes an exclusive JSON/log pair. It never installs tools,
changes environment variables, invokes containers, or clears fixture state.
Optional Linux PSS sampling walks the process tree and reads `smaps_rollup`;
this is a sampled lower-bound view, not cgroup-wide peak accounting. Reparented
or very short-lived processes can be missed. CPU time is reaped child rusage.
Record incomplete samples and do not compare sampled wall time with unsampled
wall time. Check exit statuses, logs and process cleanup separately. Each
workload starts with null stdin and its own POSIX session. The independent
`--timeout` watchdog defaults to 300 seconds and accepts a finite positive
value. A watchdog failure records `timed_out: true`, the actual child status
and returns 124 from the harness; it is not a valid timing sample. Detached
or reparented workloads are not guaranteed to be contained. Use equal
watchdog/stdin policy in both arms.

`workload.exs` accepts one trusted external Elixir fixture file returning a map.
Keep its sibling `workload_runner.exs` with it: the script delegates to the same
explicit-input runner used by the async tests, without changing VM-global argv.
Compile the tested checkout before running it. Keep both driver files and the
fixture files outside timed source trees when comparing multiple revisions. Example
fixture for a raw command scaling case:

```elixir
%{
  mode: :raw,
  stages: [%{commands: for(i <- 1..100, do: [id: "job-#{i}", command: "true"])}],
  opts: [announce?: false, emit_output?: false, budget: [cpu: 2]]
}
```

From a compiled checkout (absolute harness and fixture paths recommended):

```sh
python3 /path/to/bench/measure.py --output /path/to/results/raw-01 -- \
  mix run --no-compile --no-start /path/to/bench/workload.exs /path/to/raw.exs
```

The driver prints workload microseconds inside the already started VM and
actual results outside that interval. The Python wall timer includes VM startup,
result rendering and output. Use the same output/rendering policy in both arms.
For realistic end-to-end Mix CLI cases measure the actual task directly as well.

All modes accept an optional `opts` keyword list (default `[]`). Other
structures are rejected before execution. Workspace and Impact fixtures supply
`workspace`, `task` and optional `args`.

| Mode | Invocation | Option contract |
| --- | --- | --- |
| `:raw` | `Blitz.run!/2` | Runner options; runner defaults (including fail-fast off). |
| `:workspace` | `Blitz.MixWorkspace.run!/3` | Default workspace behavior, including fail-fast on. Nonempty `opts` are rejected; use `:workspace_plan` for explicit runner options. |
| `:workspace_plan` | `Blitz.MixWorkspace.plan/3` then `Blitz.run!/2` | Runner options applied to execution; fail-fast defaults to true, but an explicit false is honored. |
| `:impact` | `Blitz.MixWorkspace.Impact.run!/4` | Impact invocation options, including supported nested `runner:` options. |

Explicit planning is not identical to invoking the workspace API with runner
options. `plan/3` does not receive those options: for example, a shorter
execution timeout does not shorten explicitly requested inspected preflight,
and runner output options do not determine the environment used during that
planning. It uses the tested revision's normal planning defaults. Do not
present the two modes as equivalent when these differences matter. The default
workspace call remains usable on released Blitz without a newer API.

Keep configuration appropriate to the tested source's documented interface.
The driver rejects unknown Impact option keys and rejects nested runner and
new history-limit options on the released workspace API, rather than claiming
that released Impact honors them. Check actual invocation semantics for the
selected revision (including dry-run and force); do not compare unlike work.
Match command identity, prerequisites and proof, not just scenario names;
separate unsupported contracts and invalid skips from comparable performance
data. No adapters in product code.

For memory measurement add `--pss-interval 0.05` before `--`, run independent
samples, and retain the entire series. Use paired alternating order, at least
seven independent repetitions (more when variance is high), medians and spread.
Do not time fixture creation, compilation of the library, or reset work unless
that is the explicit scenario. Reset equivalent fixture states before every
cold/dirty/forced sample; preserve evidence for warm samples and compare historical return-to-state
reuse with equivalent fixtures. No performance
claim follows merely from a smaller source tree.
