defmodule Blitz.TestState.Hash do
  @moduledoc false

  @spec hash(term(), term()) :: String.t()
  def hash(domain, value) do
    :crypto.hash(:sha256, :erlang.term_to_binary({domain, value}, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  @spec short(String.t()) :: String.t()
  def short(value), do: binary_part(value, 0, min(byte_size(value), 12))
end
