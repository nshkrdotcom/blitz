# Test state

Blitz stores validation evidence, not build artifacts. A skip requires known,
complete current semantic inputs, a matching current passed record, the required
materialization and no force or opt-out. Neither root Git cleanliness nor an
old successful pipeline can replace this check.

## One v3 authority

The default root is `.blitz/test_state_v3`. An explicit `store_dir` resolves to
`<store_dir>/v3`. V1 and v2 stores are never read, migrated, deleted or used as
fallback.

```text
.blitz/test_state_v3/
  .owner/owner.json
  workspaces/<workspace-hash>/
    records/<project-hash>/<task-hash>/<command-variant-hash>.json
    inspection/<context-hash>.json
```

Only a structurally validated current record for the exact workspace, project,
task and command variant can authorize reuse. Its current input hash must match.
A new attempt replaces the previous input state for the variant; changing inputs
back does not resurrect an older pass. Different variants coexist. Missing,
unreadable, malformed, oversized or mismatched records are misses.

| Status | Meaning |
| --- | --- |
| `pending` | Attempt started or success could not be verified; never reusable |
| `passed` | Verified stable inputs, required materialization and zero exit |
| `failed` | Failed attempt; never reusable |

Skipped or blocked work does not publish success. Result summaries retain actual
exit, queue wait, child duration and bounded output; persistent evidence contains
only current identity, status and exit code. No argv, output or environment values
are persisted in task records. Keep metadata and diagnostic logs private.

## Identity and scope

Typed canonical SHA-256 hashes use the `blitz-test-state-v3` domain. Atom/string
keys, nil/false, tuple/list types and list ordering stay distinct. Unsupported
opaque terms do not become a hash via `inspect`. Inputs include:

- Project identity and owned current worktree files, effective config/lock and
  declared extra inputs, including ignored invalidators.
- Recursive local and external path dependency source/config/declaration/lock
  identity; all unresolved observations propagate uncertainty to dependents.
- Actual resolved executable, effective argv/cwd, effective inherited environment plus last-wins explicit overrides
  (including nil-unset), semantic task config, child toolchain and schema/library
  versions, plus declared consumer keys.

Resource priors, priority, host budgets, timeout, diagnostics, presentation,
output path, store location are not semantic inputs. Changing only
these advisory settings does not invalidate an exact passing task.

Tracked and nonignored untracked files are inspected from each project's own
Git worktree with NUL-delimited names. Trees without a `.git` marker in the
project or its ancestors use a pruned filesystem traversal.
Nested project roots own their own files. Generated `.git`, `.blitz`, `_build`,
`deps` and `doc` trees and the configured store are excluded before traversal;
source `docs/` and `guides/` are retained. Explicit project/config/lock/invalidator
inputs are included even if ignored. Failed inspection is unknown, never empty.
Symlinks outside declared inputs and undeclared submodules cannot silently hide
inputs. File hashing streams bytes once into a shared category table per
snapshot, with best-effort before/after identity checks and one retry. Category
hashes project the same sorted, canonically encoded file entries without
repeating entry serialization or changing the typed hash representation.

Dependency declarations are evaluated through direct Mix project APIs in a
lazy paired Elixir child. The fixed bootstrap loads the compiled inspector on
a matching runtime or compiles the same source on a distinct verified runtime.
The parent and child exchange bounded versioned JSON frames with request IDs
and a runtime handshake. Project output is separate from the protocol. Lock
AST is parsed as literals only in the child; aliases, application callbacks and
runtime configuration are not invoked. Unverified toolchains and unknown
metadata cannot authorize reuse. Trusted configuration is not a sandbox.
Locked external checkouts must correspond to their lock; editable sources must
be path dependencies or declared inputs.

Formatter/Credo configuration and explicit `--dot-formatter` files remain inputs
even when ignored. Supported literal formatter inputs/subdirectories and Credo
included/required selections are expanded freshly, so a newly created ignored
matching file changes identity. Traversal errors make inspection unknown.
Executable configuration or selections outside owned inputs make the affected
task opaque. Explicit formatter argv targets need known owned or declared inputs;
nonlocal or ambiguous mutation scope uses a conservative writer fence.

Unsetting `MIX_ENV` can leave Mix CLI task preferences ambiguous to the direct
inspector. That context, and an unresolved project CLI target preference, runs
without reusable evidence. Normal workspace construction supplies its explicit
task environment. Inspection never rewrites the actual command to establish a hit.

### Effective environment selection

All children receive the full effective environment, captured once and overlaid
with isolation, task and mapper changes (including nil unsets). Only identity
selection is narrowed: Mix/Hex/Erlang/Elixir/ERTS/Rebar/locale prefixes, explicit
path/home/XDG/language and native build/toolchain keys, every explicitly set or
unset key, plus additive workspace and task `env_keys: ["DATABASE_URL"]`. Declare
external environment inputs explicitly; absence and an empty string differ.
Keys and typed values are hashed; raw values are not task evidence.

## Consumer keys and mutation

All task env functions/MFAs require a nonempty `cache_key`, even capture-free
functions. Every command mapper requires `command_mapper_cache_key`:

```elixir
test: [args: ["test"], mix_env: "test",
       env: &MyCI.test_env/1, cache_key: "test-env-contract-v3"]
```

```elixir
Blitz.MixWorkspace.Impact.run!(workspace, :test, [],
  command_mapper: &MyCI.wrap_validation/1,
  command_mapper_cache_key: "wrapper-and-input-contract-v2")
```

A key is the consumer's promise to cover callback code, captures, external inputs
and stable validation semantics. Changing the key changes identity. Unknown custom tasks and aliases require an explicit `read_only?: true`
contract as well as a key for reuse; they use all owned files and dependencies. A non-check formatter remains a writer regardless of key.
Inherited environment, databases, network state and arbitrary external reads are
not inferred. Declare them, force execution, or set `cache?: false`.

Cache eligibility and mutation scope are separate. An opted-out known read-only
validator invalidates its own project/task evidence. A known writer invalidates
its owned project scope; dependent evidence is checked against its current
transitive inputs, including unselected projects on their next invocation.
Env callbacks are trusted producers of environment values, not mutation hooks.
An unkeyed environment callback disables reuse but does not itself imply a writer.
An unknown mapper or custom writer conservatively revokes workspace records
and holds an internal mutation fence. Declare `read_only?: true`
when an unkeyed task and its callbacks do not mutate validation inputs; it
still cannot reuse evidence without the required semantic keys. Ordinary
independent read-only pipelines retain overlap.

At readiness, current inputs are checked and a known attempted key is marked
pending before execution. After child completion, a monitored resource-accounted
worker verifies inputs while same-ID and conflicting successors remain blocked.
Stable validators may publish the pre-execution key only when both observations
are known and equal. Changed/unknown inputs yield non-reusable success.
No post-pipeline rehash certifies untested state. Standard acquisition alone may
publish a verified post-lock/materialization key if declarations/config/env stay
stable. See [Impact CI](impact_ci.md).

Keep external inputs stable throughout a run. The checks detect ordinary edits;
they provide no filesystem snapshot isolation or arbitrary ABA/edit-and-revert
guarantee. Validation evidence does not promise generated build/PLT/docs files.
For an artifact producer, `required_outputs: ["_build/my-output"]` declares
project-relative regular files. Current content hashes participate in its exact
identity; missing or changed files cause execution. A successful producer must
actually materialize every declared file. Output-only changes may publish the
post-output identity when the validation inputs remained stable. Files must be
outside the task's tracked input surface (normally ignored generated outputs).
There is no artifact restoration, directory or glob contract. Use `cache?: false`
or bootstrap/force when outputs are not explicitly declared.

## Configuration observations

Live runs own a shared observation table. Equal configuration contexts reuse
validated normalized metadata in that table or the workspace `inspection/`
directory, subject to current configuration and path closure guards. On a miss,
a fresh Elixir subprocess evaluates one context under Scheduler admission and exits. Metadata is disposable and never authorizes a task skip by
itself. Older observation keys cannot match this configuration contract.

Configuration is conventional by default: `mix.exs`, `mix.lock`, `config/`,
root `.formatter.exs` and `.credo.exs`, resolved configuration/lock paths and
selected formatter child files. Declare all additional configuration reads,
including ignored paths, per workspace project or canonical external path root:

```elixir
impact_policy: [extra_config_inputs: %{
  "apps/worker" => ["priv/config_selection.exs", "VERSION"],
  "/work/shared" => ["settings.json"]
}]
```

Values add inputs relative to the named project, or absolute declared inputs.
Unlisted projects use the same conventional model, including transitive path
projects. There is no global list or full-source configuration-guard fallback.
Workspace invalidators still apply. Validation independently covers actual
current owned source, test, configuration, lock and dependency inputs. A source
edit does not by itself invalidate configuration metadata. Reading undeclared
files or depending on task argv in project configuration is unsupported: move
such choices to explicit Mix.env/target or effective environment and declare
any additional reads. Actual executed task argv remains part of task identity.

Each cache miss requiring configuration evaluation starts a fresh, bounded
inspector subprocess using the paired toolchain. Its identity binds the paired
executable, inspector code and selected environment. The child evaluates with
empty `System.argv()` and the requested Mix environment and target. No VM is
retained or reset for another project or invocation. Relative startup flags
that change meaning with cwd are unsupported. Timeouts, malformed or
mismatched responses and runtime mismatches cannot supply passing evidence.
The admission reservation remains charged through process and temporary-resource
cleanup.

The consumer's resolved Mix graph supplies path-project metadata in the actual
scoped dependency context. Current canonical root facts are shared in the run
observation table; Git inventories, file contents and selected snapshots have
one mutation generation. Detected mutation, writer admission, fresh project
evaluation and retry advance the generation conservatively. Terminal verification
forces new reads after the command completes. Composite inventories are
rebuilt; leaf reads can be shared only within that verification and only while
their mutation revisions match. Each verification has its own read identity.
Fresh configuration evaluation also invalidates its resolved dependency and
declared configuration input scope; unknown resolution invalidates
conservatively. Independent read-only work can reuse published facts within a
generation without entering the refresh lock. Mutation revisions occupy one
atomic record, separate from the cached facts. A refresh withdraws the old
publication before reading; canceled refreshes cannot restore it. External
inputs, toolchain files and inherited env must remain stable during
the invocation except for scheduled and detectable mutations. Exact evidence is
published only after applicable current inputs are verified. Scoped mutations
invalidate overlapping facts; opaque mutations invalidate the invocation's facts.
No stat-only or clean-Git skip shortcut.

The configured project membership is resolved at invocation entry, shared by
selection, conflict planning and workspace identity. Each new invocation
discovers membership again; additions or removals change the workspace identity.
A task still observes its actual current inputs at readiness and after execution.

A requested task checks materialization at readiness using the same state as
its validation decision. A known missing prerequisite yields real acquisition
and the task is prepared again only after verification. Present prerequisites
have no command or result occurrence. Advisory plans use existing guarded
metadata only; a cache miss remains unknown, not an invented prerequisite or
passing result. They do not start an inspector or take ownership.

## Ownership, ordering and invalidation

Non-dry Impact runs acquire an atomic `.owner` directory before evidence work
and hold it through settlement. The invocation owner alone publishes records or
metadata candidates. Advisory reads do not acquire ownership; current coverage
while another owner is active is provisional. Ordinary workspace and raw runs
have no evidence ownership requirement. An ordinary task with preflight disabled
and no required outputs needs no separate configuration observation when only
one project remains or its read-only contract supplies the conflict scope.
Standard acquisition retains its materialization verification, and formatter
target discovery retains admitted preparation.

A crash can leave a stale owner marker. Never steal ownership automatically.
Inspect `.owner/owner.json`, verify that no invocation or child still uses that
exact store, and only then manually remove `.owner`. Separate store roots allow
independent invocations. Atomic same-directory replacement makes partial records
non-authoritative. Known variants become pending before admission; an unknown
variant revokes its project/task directory, a known scoped writer revokes its
owned project directory, and an opaque writer revokes the workspace namespace.
Sibling workspaces are not scanned or revoked. There is no audit journal,
publication sequence, retention mode, global index scan, or prune command.

The invocation uses scoped observation epochs for known mutation roots and an
opaque epoch for unknown writers. A fresh terminal read verifies actual current
bytes before a pass; an observation overtaken by invalidation cannot repopulate
the current cache. This does not provide snapshot isolation against external edits.
