# Benchmarking

Measure on the same native workstation with the same installed asdf-selected
Elixir/OTP combination, workload, inputs, effective environment and output
options. Compile dependencies before timed runs. Keep disposable fixture trees
and evidence state separate from the checkout. Do not provision Docker images or
install toolchains automatically.

Run raw no-op and real Mix command workloads, ordinary workspace runs, and
Impact cold (empty evidence), warm (exact current evidence), dirty (specific
input change) and forced work. Confirm actual executed IDs and skip decisions;
missing or unknown inputs must execute. Count actual equivalent work, not plans
or fabricated results. Benchmark acquisition separately and only compare equal
materialization work. Compare default admission and matched explicit budgets /
per-command estimates. Include memory pressure, failure, deadline, group cleanup
and verbose output; do not reward leaked work or incorrect skips.

Use paired alternating order, multiple independent repetitions, wall time,
process CPU time and separately sampled process-tree memory. Preserve individual
measurements, commands, proof and host conditions. Compare against the released
implementation, not only the immediately previous development revision. See
`bench/README.md` for a neutral external measurement harness. Run correctness
qualification first; no performance claim is established by static source review.
