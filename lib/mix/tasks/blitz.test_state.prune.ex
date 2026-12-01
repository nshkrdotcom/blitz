defmodule Mix.Tasks.Blitz.TestState.Prune do
  use Mix.Task

  alias Blitz.TestState.Store

  @moduledoc """
  Prune historical task passes and pipeline hints in an owned Blitz store.

  Usage:

      mix blitz.test_state.prune
      mix blitz.test_state.prune --keep-per-task 16 --keep-manifests 32
      mix blitz.test_state.prune --store-dir /tmp/blitz-state --retention audit

  Keep 32 recent passing states per project/task and 64 valid manifests by
  default. Zero discards the corresponding retained index. Audit retention
  preserves audit streams; compact retention removes them.
  """

  @shortdoc "Prune historical Blitz test state"

  @impl Mix.Task
  def run(args) do
    {opts, positional, invalid} =
      OptionParser.parse(args,
        strict: [
          store_dir: :string,
          root: :string,
          retention: :string,
          keep_per_task: :integer,
          keep_manifests: :integer
        ]
      )

    validate_invalid!(invalid)
    validate_positional!(positional)

    root = opts[:root] || File.cwd!()
    store = Store.new(root, opts)
    Store.with_lock(store, fn -> Store.prune!(store, opts) end)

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
