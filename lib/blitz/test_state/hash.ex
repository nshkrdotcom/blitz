defmodule Blitz.TestState.Hash do
  @moduledoc false

  # Only controlled terms reach this function. Deterministic external term
  # encoding preserves types and ordering without a custom canonical codec.
  def digest(term) do
    :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
    |> Base.encode16(case: :lower)
  end
end
