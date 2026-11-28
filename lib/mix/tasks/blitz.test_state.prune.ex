defmodule Mix.Tasks.Blitz.TestState.Prune do
  use Mix.Task

  alias Blitz.TestState.Store

  @moduledoc """
  Prune the v2 Blitz evidence indexes under the exclusive store lease.

  Compact retention keeps the latest eight distinct states for each workspace,
  project and task, ordered by publication sequence. Existing audit streams and
  historical v1 state are preserved. Audit retention leaves its indexes intact.
  An explicit `--store-dir` is resolved to its `v2` subdirectory.

  A busy or stale `.lease` is never stolen. Remove it manually only after verifying
  that no process is using the store, or choose a separate store directory.

  Usage:

      mix blitz.test_state.prune
      mix blitz.test_state.prune --store-dir /tmp/blitz-test-state
      mix blitz.test_state.prune --retention audit
  """

  @shortdoc "Prune v2 Blitz evidence indexes, preserving audit history"

  @impl Mix.Task
  def run(args) do
    {opts, positional, invalid} =
      OptionParser.parse(args,
        strict: [
          store_dir: :string,
          root: :string,
          retention: :string
        ]
      )

    validate_invalid!(invalid)
    validate_positional!(positional)

    root = opts[:root] || File.cwd!()
    store = Store.new(root, opts)
    Store.prune!(store)

    Mix.shell().info("Pruned Blitz test state at #{store.root}")
  after
    Mix.Task.reenable("blitz.test_state.prune")
  end

  defp validate_invalid!([]), do: :ok

  defp validate_invalid!(invalid) do
    Mix.raise("Invalid options: #{inspect(invalid)}")
  end

  defp validate_positional!([]), do: :ok

  defp validate_positional!(positional) do
    Mix.raise("Unexpected arguments: #{Enum.join(positional, " ")}")
  end
end
