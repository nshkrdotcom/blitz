defmodule Blitz.TestState.Hash do
  @moduledoc false

  @schema "blitz-test-state-v2"
  @version Mix.Project.config()[:version]

  @type observation(value) :: {:ok, value} | {:unknown, term()}

  @spec schema() :: String.t()
  def schema, do: @schema

  @spec library_version() :: String.t()
  def library_version, do: to_string(Application.spec(:blitz, :vsn) || @version)

  @spec hash(String.t() | atom(), term()) :: String.t() | nil
  def hash(domain, value) do
    case safe_hash(domain, value) do
      {:ok, digest} -> digest
      {:unknown, _reason} -> nil
    end
  end

  @spec safe_hash(String.t() | atom(), term()) :: observation(String.t())
  def safe_hash(domain, value) when is_binary(domain) or is_atom(domain) do
    with {:ok, encoded} <- canonical(value) do
      {:ok, hash_canonical(domain, encoded)}
    end
  end

  def safe_hash(_domain, _value), do: {:unknown, :unsupported_hash_domain}

  # A category can project entries already encoded by canonical/1 without
  # serializing the same file metadata again. Retain the exact list framing
  # and reject an unknown member just as safe_hash/2 does.
  @doc false
  @spec hash_encoded_list(String.t(), [observation(iodata())]) :: String.t() | nil
  def hash_encoded_list(domain, items) when is_binary(domain) and is_list(items) do
    if Enum.all?(items, &match?({:ok, _encoded}, &1)) do
      encoded = Enum.map(items, &elem(&1, 1))
      hash_canonical(domain, ["l", Integer.to_string(length(items)), ":", encoded])
    end
  end

  defp hash_canonical(domain, encoded),
    do: bytes([frame("schema", @schema), frame("domain", to_string(domain)), encoded])

  @spec bytes(iodata()) :: String.t()
  def bytes(bytes), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)

  @spec digest(binary()) :: String.t()
  def digest(digest), do: "sha256:" <> Base.encode16(digest, case: :lower)

  @spec valid?(term()) :: boolean()
  def valid?("sha256:" <> digest), do: byte_size(digest) == 64 and hex?(digest)
  def valid?(_value), do: false

  @spec short(term()) :: String.t()
  def short(nil), do: "unknown"
  def short({:unknown, _reason}), do: "unknown"
  def short("sha256:" <> digest), do: binary_part(digest, 0, min(byte_size(digest), 12))
  def short(value) when is_binary(value), do: binary_part(value, 0, min(byte_size(value), 12))
  def short(_value), do: "unknown"

  @spec canonical(term()) :: observation(binary() | nonempty_list(iodata()))
  def canonical(nil), do: {:ok, "n"}
  def canonical(false), do: {:ok, "f"}
  def canonical(true), do: {:ok, "t"}
  def canonical(value) when is_atom(value), do: {:ok, frame("a", Atom.to_string(value))}
  def canonical(value) when is_binary(value), do: {:ok, frame("b", value)}
  def canonical(value) when is_integer(value), do: {:ok, frame("i", Integer.to_string(value))}

  def canonical(value) when is_float(value),
    do: {:ok, frame("d", :erlang.float_to_binary(value, [:short]))}

  def canonical(value) when is_tuple(value) do
    with {:ok, entries} <- encode_list(Tuple.to_list(value)) do
      {:ok, ["u", Integer.to_string(tuple_size(value)), ":", entries]}
    end
  end

  def canonical(value) when is_list(value) do
    with {:ok, entries} <- encode_list(value) do
      {:ok, ["l", Integer.to_string(length(value)), ":", entries]}
    end
  end

  def canonical(value) when is_map(value) do
    value
    |> Map.to_list()
    |> Enum.reduce_while({:ok, []}, fn {key, item}, {:ok, entries} ->
      with {:ok, encoded_key} <- canonical(key),
           {:ok, encoded_value} <- canonical(item) do
        {:cont, {:ok, [{IO.iodata_to_binary(encoded_key), encoded_value} | entries]}}
      else
        {:unknown, _reason} = unknown -> {:halt, unknown}
      end
    end)
    |> encode_map()
  end

  def canonical(_value), do: {:unknown, :unsupported_semantic_term}

  defp encode_list(list), do: encode_list(list, [])
  defp encode_list([], entries), do: {:ok, Enum.reverse(entries)}

  defp encode_list([head | tail], entries) do
    case canonical(head) do
      {:ok, encoded} -> encode_list(tail, [encoded | entries])
      {:unknown, _reason} = unknown -> unknown
    end
  end

  defp encode_list(_improper, _entries), do: {:unknown, :improper_semantic_list}

  defp encode_map({:unknown, _reason} = unknown), do: unknown

  defp encode_map({:ok, entries}) do
    entries = Enum.sort_by(entries, &elem(&1, 0))
    keys = Enum.map(entries, &elem(&1, 0))

    if length(keys) == length(Enum.uniq(keys)) do
      {:ok, ["m", Integer.to_string(length(entries)), ":", Enum.map(entries, &Tuple.to_list/1)]}
    else
      {:unknown, :duplicate_canonical_key}
    end
  end

  defp frame(type, data), do: [type, Integer.to_string(byte_size(data)), ":", data]
  defp hex?(<<>>), do: true
  defp hex?(<<char, rest::binary>>) when char in ?0..?9 or char in ?a..?f, do: hex?(rest)
  defp hex?(_other), do: false
end
