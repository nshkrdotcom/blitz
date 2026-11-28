Code.require_file("../examples/fixture.exs", __DIR__)
Code.require_file("support.exs", __DIR__)
if Code.ensure_loaded?(Blitz.Admission), do: Code.require_file("policy_matrix.exs", __DIR__)
Blitz.Bench.run(System.argv())
