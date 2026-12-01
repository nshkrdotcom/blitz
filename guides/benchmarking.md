# Benchmarking

Measure on the same native workstation with the same installed asdf-selected
Elixir/OTP combination, workload, inputs, effective environment and output
options. Compile dependencies before timed runs. Keep disposable fixture trees
and evidence state separate from the checkout. Do not provision Docker images or
install toolchains automatically.

Run raw no-op and real Mix command workloads, ordinary workspace runs, and
Impact cold (empty evidence), warm (exact historical evidence), dirty (specific
input change) and forced work. Include return to a previously passed source
state and unchanged clean pipelines; check automatic acquisition and granular
invalidation with real workspace fixtures. Confirm actual executed IDs and skip decisions;
missing or unknown inputs must execute. Count actual equivalent work, not plans
or fabricated results. Benchmark acquisition separately and only compare equal
materialization work. Compare default admission and matched explicit budgets /
per-command estimates. Add scenarios for memory pressure or verbose output when
they matter to the workload. Verify failures and skips separately from timing.

Use paired alternating order, multiple independent repetitions, wall time,
process CPU time and separately sampled process-tree memory. Preserve individual
measurements, commands, proof and host conditions. Compare against the released
implementation, not only the immediately previous development revision. See
`bench/README.md` for a neutral external measurement harness; keep both
`workload.exs` and its sibling `workload_runner.exs` together. Default workspace
fixtures reject explicit runner options; explicit planning applies options to
execution, not `plan/3`, and defaults to fail-fast. Record which mode is used.
Run correctness
qualification first; no performance claim is established by static source review.
In Impact comparisons include a real dynamic Mix workspace as well as literal
project definitions. For one unchanged, evidence-enabled command, expect one
observation for a normal warm skip, two for a cold execution or immediately
admitted dirty execution, and a fresh pre-execution observation if admission
was delayed. A rejected clean manifest may add an earlier partial verification.
Count actual discovery launches and materialization reads on shared dependency
graphs, and check the shared initial planning budget with multiple dynamic
projects. Verify default ordinary planning never launches dynamic inspectors;
measure explicitly inspected preflight separately. Measure automatic pruning
in dirty/mutating runs and verify it is not added to ordinary exact warm reads.
For an owned store with many shared references, count state-file reads during
pruning separately from manifest and baseline reads; the state scan should not
scale with the number of those references. Include mixed reader/writer stages
and exclusive retries in correctness checks. Compare identical workload
semantics when exercising the optional
inherited-environment scope. Keep memory admission conservative when telemetry
is uncertain; measure idle waits and utilization rather than relaxing safety
simply to obtain a better benchmark.

Use identical null-input and watchdog policy in both measured arms. Retain
raw per-run JSON/logs, exact command and work/skip assertions, toolchain and
fixture identity. Treat a harness timeout, different effective environment or
unsupported released option as a failed comparison, not a speed result.
