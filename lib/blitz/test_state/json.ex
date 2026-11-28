defmodule Blitz.TestState.Json do
  @moduledoc false

  @type metadata :: atom() | binary() | list() | number() | tuple() | map()
  @type decode_error ::
          :duplicate_json_key
          | :invalid_json
          | :trailing_data
          | {:unexpected_end, non_neg_integer()}
          | {:invalid_byte, non_neg_integer(), byte()}
          | {:unexpected_sequence, non_neg_integer(), binary()}

  # This is a transport wrapper, never the canonical semantic hash encoding.
  @spec encode!(metadata()) :: String.t()
  def encode!(value), do: value |> normalize() |> JSON.encode!()

  @spec decode(binary()) :: {:ok, term()} | {:error, decode_error()}
  def decode(binary) when is_binary(binary) do
    decoders = [
      object_start: fn _acc -> %{} end,
      object_push: fn key, value, acc ->
        if Map.has_key?(acc, key), do: throw(:duplicate_json_key)
        Map.put(acc, key, value)
      end,
      object_finish: fn acc, parent -> {acc, parent} end
    ]

    case JSON.decode(binary, nil, decoders) do
      {value, nil, rest} ->
        if whitespace?(rest), do: {:ok, value}, else: {:error, :trailing_data}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    _error in [ArgumentError, UnicodeConversionError] -> {:error, :invalid_json}
  catch
    :duplicate_json_key -> {:error, :duplicate_json_key}
  end

  @spec decode!(binary()) :: term()
  def decode!(binary) do
    case decode(binary) do
      {:ok, value} -> value
      {:error, reason} -> raise ArgumentError, "invalid JSON: #{inspect(reason)}"
    end
  end

  @spec normalize(metadata()) :: term()
  def normalize(value) when is_nil(value) or is_boolean(value) or is_number(value), do: value
  def normalize(value) when is_binary(value), do: Blitz.OutputBuffer.safe_text(value)
  def normalize(value) when is_atom(value), do: Atom.to_string(value)
  def normalize(value) when is_list(value), do: Enum.map(value, &normalize/1)

  def normalize(value) when is_tuple(value) do
    %{"type" => "tuple", "items" => value |> Tuple.to_list() |> Enum.map(&normalize/1)}
  end

  def normalize(%_{}), do: raise(ArgumentError, "JSON metadata must not contain structs")

  def normalize(value) when is_map(value) do
    Enum.reduce(value, %{}, fn {key, item}, acc ->
      key = normalize_key!(key)
      if Map.has_key?(acc, key), do: raise(ArgumentError, "ambiguous JSON object key")
      Map.put(acc, key, normalize(item))
    end)
  end

  def normalize(_value), do: raise(ArgumentError, "unsupported JSON metadata")

  defp normalize_key!(key) when is_atom(key), do: Atom.to_string(key)

  defp normalize_key!(key) when is_binary(key) do
    if String.valid?(key), do: key, else: raise(ArgumentError, "invalid UTF-8 JSON key")
  end

  defp normalize_key!(_key), do: raise(ArgumentError, "JSON object keys must be strings or atoms")

  defp whitespace?(<<>>), do: true
  defp whitespace?(<<byte, rest::binary>>) when byte in [9, 10, 13, 32], do: whitespace?(rest)
  defp whitespace?(_rest), do: false
end
