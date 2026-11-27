# Repository guidelines

- `lib/` owns the one resource scheduler, command execution, workspace planning,
  and impact/test-state support. Do not reintroduce a separate flat executor,
  per-stage worker caps, host-class multipliers or legacy API adapters.
- `Blitz.run/2` takes a stage plan; results are grouped by stage in input order.
  Keep all callers on that contract. Prefer removal and consolidation over
  duplicate APIs. Preserve meaningful coverage when replacing obsolete tests.
- Resource estimates describe command demand, not developer machines. Keep
  machine sizing in `Blitz.Resources`; check real memory headroom and available
  CPU limits. Do not claim hard isolation where only advisory accounting exists.
- No direct runtime OS environment reads/writes in `lib/**`. Use explicit
  command env maps, config and Mix project state. No env-backed scheduling,
  dependency-source or test-state defaults. Do not mutate global env to size jobs.
- Keep process supervision, bounded output and exact exit statuses intact. Do
  not use timing sleeps to assert parallelism; synchronize observable events.
- `test/` owns regression coverage. README, guides and changelog must describe
  actual behavior and breaking changes; retain every historical version link.
- Use targeted tests while editing, then format, warnings-as-errors compile,
  full tests, strict Credo, Dialyzer and docs once at the stopping point.
- Do not publish or tag as part of development validation.
