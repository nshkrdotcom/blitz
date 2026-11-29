# Migrating to 0.6.0

0.6.0 intentionally changes evidence persistence and identity before 1.0. The
stage-plan API, same-ID ordering, grouped results, exact exits, bounded logs and
single scheduler remain. There is no legacy skip adapter.

| Previous behavior | 0.6.0 contract |
| --- | --- |
| `.blitz/test_state_v1` or `test_state_v2` | Cold `.blitz/test_state_v3`; old stores untouched and never read |
| Explicit store directory used directly | Always `<store_dir>/v3` |
| Root-clean pipeline shortcut, baseline and manifest coverage | Only current validated current-record coverage |
| `fast_skipped?`, baseline decision fields, collapsed warm summary | One summary per supplied spec; explicit exact/unknown/prerequisite reasons |
| Historical indexes, NDJSON, retention and prune | One current JSON record per workspace/project/task/command variant; no migration |
| Planning-time hash publication | Ready-boundary inputs, pending revocation, post-execution verification |
| Lockfile self-invalidation option | Acquisition always includes actual lock identity; removed policy key raises |
| Implicit operator source overlay paths | Explicit `impact_policy.workspace_invalidators`; root `mix.exs` remains generic |
| Callback name/arity considered identity | Nonempty `cache_key` for task env callback/MFA, `command_mapper_cache_key` for mapper |
| Custom/alias tasks assumed by friendly name | Explicit `read_only?: true` and stable key, or no reuse; full custom input surface |
| Writing formatter reusable | Never reusable; check-only format with safe supported args remains eligible |
| Passed evidence used as artifact assumption | Dependency materialization checked; generated files may be declared with `required_outputs` or provisioned explicitly |
| Automatic Mix-to-Elixir ANSI rewrite | Exact requested executable/argv; opt into supported color explicitly |
| Universal Mix resource prior | Argument-aware priors and preserved partial overrides |
| Whole-CPU quota floor and parent scheduler cap | Authoritative mCPU and OS/affinity/quota capacity |
| `Resources.detect().cpu`, `.memory_mib` and `Resources.headroom/1` | `cpu_millicpus`, tagged `initial_sample`, explicit and physical limits; no flattened fields or legacy accessor |
| Initial memory headroom treated as fixed ceiling | Dynamic baseline/reservations/sample debits, strict pressure fallback and bounded retry |
| No shared runner CLI options | Workspace `/4`, outer impact `runner_opts`, reserved `--blitz-*` switches |
| No CPU elasticity | Fully implemented experimental Linux opt-in; default remains false |

Remove `impact_policy: [deps_get_lockfile_self_invalidation: ...]`. This is not
the older removed `isolation.lockfile` option; neither is supported. The standard
acquisition key now includes the lock, and post-fetch publication verifies the
resolved materialized state. Deleting a required checkout prevents an old pass
from suppressing required fetches. Scope includes env/target, paths, declarations
and supported acquisition restrictions; prod-only and test scopes are distinct.

Use `required_outputs` for explicitly named generated files, or `cache?: false`
for producers whose undeclared generated artifacts are needed. A non-cacheable
known reader invalidates its own task; `read_only?: true` can declare that scope
for unkeyed callbacks without enabling reuse. Known writers revoke their owned
scope; dependent input identities are rechecked. Unknown-scope writers still
fence/invalidate conservatively. Configuration observations may be reused across
invocations, but they never substitute for current validation input evidence.
Unknown inspection always runs without reusable evidence. Forced failures and
pending crashes defeat prior passes; there is no alternate baseline escape.

## Configuration and prerequisite changes

The conventional configuration guard is now default. The former
`inspection_inputs` opt-in and list form are removed. Declare only additional
configuration reads with `impact_policy: [extra_config_inputs: %{"apps/api" =>
["VERSION"]}]` (or use a canonical absolute external root as the key). Omit the
option for conventional projects. All projects use this same contract. Do not
read undeclared source or depend on `System.argv()` in `project/0`; use explicit
Mix environment/target or environment inputs, and declare file reads. Each needed uncached context uses a fresh subprocess. Guarded metadata can be
reused across compatible requests.
Existing v1 and v2 passes and observations remain untouched; changed semantic keys
require fresh exact evidence. Ordinary execution and Impact now resolve real
prerequisites in the common scheduler. No placeholder preflight counts; real
acquisition results are attached to the dependent task's summary. A cold
advisory plan does not inspect and reports unknown inputs rather than asserting
materialization or passing evidence.

## Upgrade sequence

1. Keep old v1/v2 files for rollback, change the dependency to 0.6.0, and update
   code using removed plan/summary fields. Review task resource estimates and
   actual alias/custom task semantics. Do not lower truthful estimates merely
   to bypass physical admission limits.
2. Configure consumer invalidators explicitly. Add keys covering callback code,
   captures and external inputs where stable validation is valid. Otherwise
   force/disable reuse. Ensure mapper IDs/cwd and artifact scopes are consistent.
3. Run the complete actual pipeline with force and required materialization.
   Run build/docs/PLT producers if their outputs are needed. Plain workspace or
   explicit bootstrap remains available. Do not populate evidence with no-op
   commands as proof of validation.
4. Inspect a warm dry-run with `--explain`, then a live warm run. Expect one
   summary per spec, valid exact skips and explicit unknown/prerequisite reasons.
   Dry-run after writers is provisional, not a promise of later skips.
5. Exercise a dirty sibling or two-hop path edit, a deleted checkout, and a forced
   failure followed by a normal rerun. Check explicit color/output/exit behavior
   and CLI passthrough. Impact child arguments now must follow `--`; prefix typos
   fail immediately. Plain workspace preserves its child-token ordering.
6. Use a separate store root for independent concurrent runs. Investigate a stale
   owner marker and verify no process uses the store before manually deleting only
   its `.owner` directory. Never automatically steal a lock.

All new runner options are strict. `memory_wait_timeout` is a nonnegative number
of milliseconds, default 15,000; diagnostics is `:off`, `:summary` or `:trace`;
elastic CPU is boolean and false by default. Timeouts measure executing children,
not queue/inspection. No environment-backed policy or hidden BEAM configuration
is introduced. See [Resource scheduling](resource_scheduling.md) for exact math
and limitations and [Test state](test_state.md) for persistence semantics.
