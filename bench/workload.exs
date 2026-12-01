# Execute a trusted external fixture description. Compile the tested checkout
# before invoking this driver; keep the sibling workload_runner.exs with it.
Code.require_file("workload_runner.exs", __DIR__)
[fixture] = System.argv()
Blitz.Bench.Workload.run_file!(fixture)
