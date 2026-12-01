# Repository guidelines

- Preserve useful released product capabilities and downstream ergonomics.
  Simplify implementation machinery, not features. One static resource-aware
  scheduler serves raw, ordinary workspace and Impact execution. Do not add
  legacy adapters, old-format readers, numbered implementation branches,
  synthetic orchestration jobs or retained inspectors.
- Automatic Mix discovery, acquisition, granular input profiles and historical
  evidence are core workspace features. Additional contracts are optional
  extensions. Exact passing evidence is authoritative; revoke before work and
  publish only verified success. Ordinary execution does not use evidence.
  Default ordinary planning to literal/filesystem preflight; inspected
  ordinary preflight is explicit. Unknown discovery never authorizes automatic
  acquisition. Bound isolated discovery, classify actual command semantics consistently for
  reuse and writer fencing, and never retain observations across admission waits.
  Preserve all valid historical reuse by default; optional finite retention
  limits bound compact history. Prune invalid records after mutations, not on
  unchanged warm reads.
  Reuse the surviving-pass set only within exclusively owned pruning; disk
  evidence stays authoritative outside that operation. Retry unexpected writers exclusively before
  launching them, using the existing scheduler.
- Resource estimates describe demand, not developer machines. Keep CPU/memory
  sizing in Resources, expose resolved command estimates, use explicit options,
  and do not claim kernel isolation. Preserve useful released public contracts
  without old-data readers or parallel implementations.
  Preserve deadlines, conditional process supervision, exact argv and output.
  No new mandatory external runtime utilities or third-party runtime deps.
- No Blitz-specific environment variables or global environment mutations.
  Read the effective environment only where needed for child execution and
  evidence identity. Do not use it for scheduling or store defaults. Default to
  complete effective environment identity; an explicit workspace or task input
  scope may narrow inherited inputs but must never omit child overrides or
  protected toolchain inputs.
- Keep all ExUnit cases async. Use private fixture paths, process-local IO,
  message/monitor/socket synchronization and isolated child BEAMs only for
  genuinely VM-global test settings. No sleeps or elapsed-time assertions for
  ordering; real deadline tests must exercise actual deadlines. Preserve
  behavioral tests and keep README, guides and changelog accurate.
  Tag inherently expensive native integration and deadline tests as `:slow`
  only after eliminating avoidable work. Default tests exclude this tag;
  qualification and CI must include it. Keep
  historical release links.
- Use native existing asdf installations (one Elixir 1.18 and one 1.20).
  Ordinary project dependency downloads/updates, lockfile resolution, PLTs and
  local builds are authorized. No Docker, system package installation or global
  toolchain changes. Format, compile with warnings as errors, test, strict
  Credo, Dialyzer, docs and package checks. Commit verified changes locally when
  assigned implementation/qualification work. Do not tag, push or publish.
