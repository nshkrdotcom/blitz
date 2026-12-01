# Repository guidelines

- Keep a single static command scheduler. Ordinary workspace execution must
  consist only of actual commands and must not open Impact evidence or evaluate
  child project configuration. Impact wraps that scheduler's ready decision and
  actual execution; do not add synthetic preparation or verification jobs.
- Preserve explicit input/dependency declarations and fail-closed evidence.
  Unknown inputs execute without reusable proof. Do not reintroduce inspectors,
  caches, baseline manifests, history, migration, or automatic stale-owner
  recovery. No versioned implementation names, compatibility shims or flags.
- Resource demand describes the work, not host size. No elasticity or pressure
  heuristics. CPU and memory estimates are advisory, not kernel containment.
- Exact argv, cwd, effective environment and process lifecycle matter. Retain
  bounded tails and report native exit statuses. Test overlap via
  synchronization, not timing assumptions; test rapid exit and owner death.
- Configuration is explicit function/task options. Do not create Blitz-specific
  environment variables or mutate global environment for scheduling. Standard
  Mix/Hex child variables and effective environment observation are intentional.
- Qualify on native, already installed asdf-selected Elixir/OTP toolchains only.
  No Docker, container provisioning, automatic installs, or global toolchain
  changes. Use one installed Elixir 1.18 pair and one installed Elixir 1.20 pair.
  Ordinary project dependency operations and regular local commits are
  authorized. Do not tag, push or publish without explicit authorization.
- Run formatting, warnings-as-errors compilation, full tests, strict Credo,
  Dialyzer, docs, examples and package inspection. Keep source and tests honest
  about scope. Benchmark against the released implementation with equivalent
  actual work and verified evidence decisions; never hide a correctness defect
  or regression behind a changed workload.
