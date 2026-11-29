# Test suite architecture

Run `mix test --warnings-as-errors --max-cases 6` from the repository root.
Use `--slowest 10` only for isolated profiling because it serializes cases.
The helper defaults to at most six concurrent ExUnit cases; `--max-cases`
may be supplied explicitly. This controls the test runner, not Blitz.

## Isolation and coverage

- Use asynchronous cases by default. Split long integration groups so that
  independent fixtures can run concurrently. Only tests deliberately changing
  parent `MIX_ENV`, ANSI application settings or the global process-capability
  cache remain synchronous. Restore the prior setting, including absence.
- Test scheduler policy with deterministic providers and observable command
  gates. Capacity in these tests is supplied explicitly; subprocesses still
  execute through the actual process runner. Never infer ordering from sleeps.
  A watchdog detects a missing event, not the expected elapsed runtime.
- Test task-selection matrices with declared, protocol-validated dependency
  graphs, real file fingerprints and the real evidence index. The internal
  advisory inspection seam is unavailable to live execution. Keep real Mix
  coverage for dynamic declarations, lock parsing, dependency acquisition,
  transitive changes, missing outputs, cache validity and actual failed tests.
- Use real processes to verify process-group cleanup, deadlines and exact
  output. When a test requires child output or a PID, first observe readiness;
  do not require a child to start within the deadline under test. Long-running
  child commands are intentional cancellation fixtures, not test-side waits.
- Use `test/support/fixture_helper.exs` for unique temporary directories and local Git
  initialization. Share project builders and avoid network fixtures. Test-only
  explicit BEAM flags bound the child VMs used by inspection fixtures; they do
  not alter the production executor or performance benchmark configuration.
- The test support modules are explicitly loaded in `test_helper.exs` before
  cases run. Keep fixture data owned by the case rather than module-global
  processes, directories or mutable caches.

The suite is separate from the performance benchmark. Passing tests establish
behavior, not a measured performance improvement in downstream consumers.
