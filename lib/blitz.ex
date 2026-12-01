defmodule Blitz do
  @moduledoc """
  Resource-aware local command execution for Elixir tooling.

  Every run is an ordered list of stages. Commands sharing an id across stages
  form a pipeline; different ids are independent. A single-stage plan runs an
  ordinary parallel batch. The scheduler admits work against one machine budget.
  """

  alias Blitz.{Command, Error, Result, Runner}

  @type stage :: %{required(:commands) => [Command.t()], optional(:task) => atom()}
  @type option ::
          {:budget, keyword()}
          | {:timeout, timeout()}
          | {:memory_wait_timeout, non_neg_integer()}
          | {:fail_fast?, boolean()}
          | {:announce?, boolean()}
          | {:emit_output?, boolean()}
          | {:prefix_output?, boolean()}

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
