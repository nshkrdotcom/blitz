# Downstream integration

Declare Blitz as a tooling dependency. Use one stage plan, not per-project
nested runner invocations. `Blitz.command/1` accepts an explicit executable and
argv, resources, id, cwd, environment overrides, required paths and optional
output path. `Blitz.run!/2` raises on failure; `Blitz.run/2` returns grouped actual
results and a structured error. Commands of one id are ordered; for a global
barrier, use separate completed invocations. Avoid write conflicts on shared
build/dependency directories.

A controlling Mix project supplies `:blitz_workspace` in `project/0`, or callers
pass the equivalent keyword/map to `Blitz.MixWorkspace.plan/3`, `run!/4`, or
`Impact.run!/4`. Workspace keys: `root`, `projects`, `tasks`, `isolation`,
`dependencies`, `inputs`. Projects can be paths or globs; only directories
containing `mix.exs` are selected. Physical aliases within the selection are
rejected. `projects` defaults to `["."]`; `root` defaults to cwd.

Task keys: `args` (required), `mix_env`, `color`, `env`, `resources`, `acquire`,
`requires`, `read_only?`, `evidence`, `inputs`, `required_outputs`. Unknown keys
are rejected. `mix_env: :inherit` uses the controlling `Mix.env()`. Explicit
`color: true` appends `--color` unless a color flag is already present. No
implicit color rewrite. `env` may be a map/list, a unary callback, or an MFA
whose first argument is a context with `project_path`, `project_root`, `root`,
`task`, and `task_config`. Explicit `nil` removes an inherited variable.

Isolation keys: `deps_path` and `build_path` (default true), `hex_home` (default
nil, share normal Hex cache), `unset_env` (default `["HEX_API_KEY"]`). They use
only standard Mix/Hex process environment semantics: `MIX_ENV`, `MIX_DEPS_PATH`,
`MIX_BUILD_PATH`, optional `HEX_HOME`, and explicit unsets. Callback overrides are
applied last. No global environment mutation or Blitz-specific variable is
needed. The caller is responsible for environments with external mutable inputs,
including database names, credentials and cache paths. `hashed_project_name/3`
can derive a byte-bounded project-local name. Do not pass secrets as command
arguments when announcements/logs may be visible.

`acquire: :task` names one configured acquisition task; it cannot recursively
acquire. It runs for each selected project, followed by the actual requested
command of that id. `requires` checks the declared materialization paths, not
provenance; configure acquisition to verify lock/checkouts as necessary. For
Impact, declare the complete dependency graph and input contract or do not opt
into evidence. Ordinary execution never opens evidence stores.

## CLI

Both Mix tasks accept `--blitz-cpu`, `--blitz-memory-mib`, `--blitz-timeout`
(milliseconds or `infinity`), `--blitz-memory-wait-timeout` (milliseconds), and
boolean pairs `--blitz-fail-fast` / `--no-blitz-fail-fast`, `--blitz-announce` /
`--no-blitz-announce`, `--blitz-emit-output` / `--no-blitz-emit-output`, and
`--blitz-prefix-output` / `--no-blitz-prefix-output`. Unknown reserved flags are
errors. Impact accepts `--force` (`-f`), `--dry-run`, `--explain`, `--store-dir`.
Use `--` before child arguments to prevent interception. Options take explicit
values; no environment defaults. A direct `run!` workspace invocation defaults
to fail-fast; raw runs default to continuing independent work.

There are no adapters, legacy flags, historical manifest authorities, or
retention/prune tasks. Replace obsolete configuration rather than translating it
inside Blitz.
