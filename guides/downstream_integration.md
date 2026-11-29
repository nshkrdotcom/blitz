# Downstream integration

Use a sibling path while developing a consumer with Blitz:

```elixir
{:blitz, path: "../blitz", runtime: false}
```

For a released dependency use `{:blitz, "~> 0.6.0", runtime: false}` when that
version is available. Consumers with narrow Dialyzer PLTs may require `:blitz` in
`plt_add_apps`. Blitz does not select dependency sources or publish releases.

## Configuration and isolation

```elixir
blitz_workspace: [root: __DIR__, projects: [".", "apps/*"], tasks: [
  deps_get: [args: ["deps.get"], preflight?: false],
  format: [args: ["format", "--check-formatted"]],
  compile: [args: ["compile", "--warnings-as-errors"]],
  test: [args: ["test"], mix_env: "test"],
  docs: [args: ["docs", "--warnings-as-errors"], cache?: false]
]]
```

No routine machine-specific resource overrides are needed. `resources` describes
workload demand, `budget` imposes an intentional advisory ceiling. Preserve
per-project mutable artifact/database/port isolation. Independent IDs must be
safe to overlap; normal read-only chains do not have a global stage barrier.
Raw callers use stages even for one batch, and repeated IDs form ordered chains.

Default isolation is `deps_path: true`, `build_path: true`, `hex_home: nil`,
`unset_env: ["HEX_API_KEY"]`. Child `MIX_ENV` comes from configured `mix_env` or
current Mix project state, with final explicit callback overrides honored.
Environment pairs normalize last-wins; nil unsets. No library defaults read or
mutate global OS environment. Shared Hex home is normal; per-project Hex home is
an explicit choice. Physical dependency scope is rechecked at readiness.

```elixir
test: [args: ["test"], mix_env: "test", env: &MyCI.project_env/1,
       cache_key: "database-name-and-test-input-contract-v2"]
```

Callbacks receive `project_path`, `project_root`, workspace `root`, `task`, and
`task_config`. MFA forms `{module,function}` and `{module,function,args}` are
supported. Stable consumer keys must cover callback implementation/captures and
external inputs. Dynamic/ignored/external data that cannot be modeled requires
force or `cache?: false`. A key does not make a mutating formatter reusable.

`command_mapper` must preserve project ID and cwd and requires its own nonempty
`command_mapper_cache_key` to reuse evidence. The effective executable/argv/env
are fingerprinted; explicit resource overrides survive normalization while
inferred priors recalculate. A keyed custom mapper asserts stable validation
semantics over its declared input scope. Custom toolchains are not substituted
with an unrelated PATH Elixir to inspect them. Unsupported pairing runs without
reusable evidence. Display flags never rewrite child invocation or BEAM settings.
Use `color: true`, an explicit supported `--color`, or explicit child environment
when color is desired.

## Consumer pipelines and option propagation

Keep the consumer's familiar CI entry point, replacing local worker heuristics
with the shared scheduler:

```elixir
Blitz.MixWorkspace.run!(workspace, :test, [], timeout: 120_000)
Blitz.MixWorkspace.Impact.run!(workspace, :test, [],
  runner_opts: [timeout: 120_000, fail_fast?: false, diagnostics: :summary])
```

Raw runs default to collect-all; workspace/impact default to fail-fast. Active
children finish after failure, while failed same-ID successors remain blocked.
Impact persists actual outcomes before raising. Every requested spec gets its
own success summary, including warm skips; no fake Result represents a skip.

```sh
mix blitz.workspace test --seed 0 --blitz-cpu=2
mix blitz.workspace test --blitz-timeout 120000 -- --seed 0
mix blitz.workspace.impact --dry-run test --explain -- --seed 0
```

Plain workspace retains remaining child tokens in order. Impact strictly accepts
only recognized prefix options and one task; child args must follow `--`.
Reserved switches after the first `--` are child tokens too. Available runner
switches cover CPU, memory, timeout, memory wait timeout, fail-fast, announcement,
output, prefixes, diagnostics and opt-in elastic CPU. Unknown reserved switches
are errors, and duplicate recognized options use the last occurrence.

## Explicit operator policy

Operator overlays remain owned by their tools. 0.6.0 removes implicit
repository-specific invalidator paths; configure them if relevant:

```elixir
opts = [
  impact_policy: [workspace_invalidators: [
    ".mix_workspace_ops/sources.tsv",
    "build_support/dependency_resolver.exs",
    "build_support/workspace_contract.exs"
  ]],
  runner_opts: [diagnostics: :summary]
]
Blitz.MixWorkspace.Impact.run_many!(workspace, [:compile, :test], opts)
```

Root `mix.exs` remains a generic invalidator. `only_projects` restricts execution
without removing transitive/external dependencies from identity. Unknown or
failed inspections cannot skip. Keep external inputs stable during validation;
pre/post checks are best-effort observations, not filesystem snapshots.

## Bootstrap and qualification

Exact validation evidence does not restore deleted `_build`, docs or PLTs.
Declare `required_outputs` for specific generated regular files to require their
current contents before reuse. Use `cache?: false` for undeclared required
artifact producers or run explicit bootstrap/force.
Acquisition has its own actual lock/deps/env/target/`--only` scope and verifies
applicable materialization. A successful prod-only fetch cannot certify test
dependencies. `preflight?: false` assigns bootstrap to the consumer.

Store leases coordinate evidence only; independent runs have independent resource
budgets. Use separate explicit store directories for independent concurrent runs.
Do not remove `.lease` until verifying no process uses that store. V1 state stays
untouched for rollback, and explicit roots now contain a `v2` child directory.

For conventional Mix configurations, declare configuration inputs per known
workspace project, for example `impact_policy: [inspection_inputs: %{"apps/api" => []}]`,
after verifying `project/0` and its helpers read only the normal config inputs.
List any additional configuration inputs explicitly, including nested
formatter/Credo files read by project code outside the resolved configuration
selection. Unlisted path projects
retain the default complete guard; a global list opts the entire closure into
the narrower contract. Never use either form to ignore test or source changes
in actual validation identity. An unkeyed read-only
callback may use `read_only?: true` to avoid a global mutation fence without
allowing result reuse.

An independent, opt-in `impact_policy: [inspection_schedulers: 2]` requests
that scheduler count only for the isolated inspection VM. Use it only if all
configuration in the inspected dependency closure is invariant to the VM
runtime differences caused by scheduler sizing. Actual commands, their
resource estimates, and host admission are unchanged. See the explicit
contract in [Test state](test_state.md); do not treat it as a universal default.

Validate an actual consumer workload: cold and warm runs, dirty docs/test/source,
a transitive/sibling change, required checkout deletion, callback keys, forced
failure and subsequent rerun, output bytes and argv passthrough. Run full normal
consumer release gates too. Measure equivalent executed work, wall time and
available pressure/memory observations before claiming a speedup. See
[Migrating to 0.6.0](migration_0_6.md) and [Measuring Blitz](benchmarking.md).
