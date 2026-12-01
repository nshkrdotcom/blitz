# Native benchmark harness

`measure.py` measures a supplied native command, without knowing which revision
it is running. It writes an exclusive JSON/log pair. It never installs tools,
changes environment variables, invokes containers, or clears fixture state.
Optional Linux PSS sampling walks the process tree and reads `smaps_rollup`;
this is a sampled lower-bound view, not cgroup-wide peak accounting. Reparented
or very short-lived processes can be missed. CPU time is reaped child rusage.
Record incomplete samples and do not compare sampled wall time with unsampled
wall time. Check exit statuses, logs and process cleanup separately.

`workload.exs` accepts one trusted external Elixir fixture file returning a map.
Compile the tested checkout before running it. Keep the driver and fixture
files outside timed source trees when comparing multiple revisions. Example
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

Other fixture modes: `:workspace` (real default workspace call),
`:workspace_plan` (plan and run with explicit `opts`), `:impact` (single Impact
call). Supply `workspace`, `task`, optional `args` and `opts`. Keep configuration
appropriate to the tested source's documented interface. Match command identity,
prerequisites and proof, not just scenario names; separate unsupported contracts
and invalid skips from comparable performance data. No adapters in product code.

For memory measurement add `--pss-interval 0.05` before `--`, run independent
samples, and retain the entire series. Use paired alternating order, at least
seven independent repetitions (more when variance is high), medians and spread.
Do not time fixture creation, compilation of the library, or reset work unless
that is the explicit scenario. Reset equivalent fixture states before every
cold/dirty/forced sample; preserve evidence for warm samples and compare historical return-to-state
reuse with equivalent fixtures. No performance
claim follows merely from a smaller source tree.
