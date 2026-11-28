defmodule Blitz do
  @moduledoc """
  Resource-aware local command execution for Elixir tooling.

  Every run is an ordered list of stages. Commands sharing an id across stages
  form a pipeline; different ids are independent. A single-stage plan runs an
  ordinary parallel batch. The scheduler admits work against one machine budget.

  `run/2` returns results grouped in input stage order, including empty groups.
  Failures block later commands with the same ID; independent work continues
  unless `fail_fast?: true`. `run!/2` raises `Blitz.Error` after actual outcomes
  are collected. Neither blocked work nor an internal evidence skip fabricates
  a successful `Blitz.Result`.

  Options are strict: `budget: [cpu: positive_integer, memory_mib: positive_integer]`,
  `timeout: positive_milliseconds | :infinity`, `fail_fast?` (false), `announce?`,
  `emit_output?`, `prefix_output?` (all three true), `memory_wait_timeout` (15_000
  milliseconds, zero allowed), `diagnostics: :off | :summary | :trace` (:off), and
  `elastic_cpu?` (false). A timeout starts at child execution, not queueing.
  Diagnostics are independent of ordinary announcements and child output.

  Resource estimates are advisory; they do not resize child VMs or enforce OS
  isolation. Experimental elasticity is an explicit Linux-only opt-in and falls
  back to nominal admission if its scoped pressure observations are unavailable.
  Display options never change child executable, arguments, or environment.
  """

  alias Blitz.{Command, Error, Result, Runner}

  @type stage :: %{required(:commands) => [Command.t()], optional(:task) => atom()}
  @type option ::
          {:budget, keyword()}
          | {:timeout, timeout()}
          | {:fail_fast?, boolean()}
          | {:announce?, boolean()}
          | {:emit_output?, boolean()}
          | {:prefix_output?, boolean()}
          | {:memory_wait_timeout, non_neg_integer()}
          | {:diagnostics, :off | :summary | :trace}
          | {:elastic_cpu?, boolean()}

  @doc "Build a command with machine-independent resource estimates."
  @spec command(keyword() | map()) :: Command.t()
  def command(attributes), do: Command.new(attributes)

  @doc "Execute stages, returning input-ordered results grouped by stage."
  @spec run([stage()], [option()]) ::
          {:ok, [[Result.t()]]} | {:error, Error.t(), [[Result.t()]]}
  def run(stages, opts \\ []), do: Runner.run(stages, opts)

  @doc "Execute stages and raise if any command fails."
  @spec run!([stage()], [option()]) :: [[Result.t()]]
  def run!(stages, opts \\ []) do
    case run(stages, opts) do
      {:ok, results} -> results
      {:error, error, _results} -> raise error
    end
  end
end
