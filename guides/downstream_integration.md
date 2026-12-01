# Downstream integration

Use a sibling path dependency while developing Blitz and its consumer together:

```elixir
{:blitz, path: "../blitz", runtime: false}
```

After coordinated validation and publication of Blitz, replace the path with
`{:blitz, "~> 0.6.0", runtime: false}` and resolve the published version. Ensure
the consumer recompiles the local Blitz dependency when the sibling changes.
Blitz does not choose dependency sources. Existing explicit operator overlays
remain the responsibility of their owning tool and are fingerprinted by impact CI.

## Consumer CI

Keep the consumer's familiar `mix ci` entry point. It should construct the
correct stage plan and let Blitz schedule it. Commands sharing an id across
stages must really depend on one another. Different ids must be safe to overlap;
Blitz does not infer shared mutable files, ports, databases or application state.
A consumer with independent test shards normally needs only one stage:

```elixir
commands = for {id, files} <- shards do
  Blitz.command(id: id, command: "mix", args: ["test" | files],
    cd: project_root, resources: [cpu: 2, memory_mib: 768])
end

Blitz.run!([%{commands: commands}])
```

If a shell script prepares isolation before invoking Mix, declare that wrapper's
real workload demand rather than treating it as a tiny shell command. Remove
repo-local worker-count heuristics, CPU-slot allocators and `max_concurrency`
settings. Do not remove necessary build/dependency isolation or release gates.
Budget ceilings are exceptional limits, not machine-class presets.

For workspace pipelines, call `Blitz.MixWorkspace.Impact.run_many!/3` with the
ordered task families and explicit task options. `command_mapper` can adapt
commands to consumer wrappers; `only_projects` can select project subsets.
The mapper must preserve project ids and provide resource estimates for the
actual workload. Opaque mapped commands are fenced writers unless the task
explicitly establishes `read_only?: true`; an evidence key alone is not such
an assertion. Conventional Mix commands retain automatic classification.
For exact validation, use `force: true` or non-impact execution.
Blitz performs automatic acquisition using conventional or dynamically resolved
lockfile and dependency paths and active declarations. Preserve the optional
configured `deps_get` task and `preflight?` control. A default acquisition
command is available when none is configured. Set an inherited environment
input scope once for the workspace if appropriate; task-specific overrides
remain optional. Do not exclude variables that affect configuration or work. Additional custom
outputs or inputs can be declared where a task needs them; do not duplicate
the Mix dependency graph. Use `--` before child-only flags in Impact CLI calls.
Ordinary workspace runs remain non-authoritative for Impact evidence; use
Impact for validation whose successful outcome should be reusable.

## Validation

Check a clean and dirty workspace, per-project isolation, source-overlay
invalidation, forced execution, correct failure propagation, and one full
consumer workload. Record wall time and memory pressure when comparing scheduling
policies. Do not infer speedup from the configured CPU count. A single actual
consumer run after integration is more useful than repeated synthetic release
qualifications. See [Resource scheduling](resource_scheduling.md) for limitations
on advisory admission, timeouts and estimated memory.
