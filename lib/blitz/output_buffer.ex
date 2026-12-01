defmodule Blitz.OutputBuffer do
  @moduledoc false

  @line_bytes 16_384
  defstruct [
    :id,
    :output_device,
    :tail_store,
    :tail_store_key,
    emit_output?: true,
    prefix_output?: true,
    buffer: "",
    truncated?: false,
    tail_limit: 50,
    sequence: 0,
    tail_queue: {[], []},
    tail_count: 0
  ]

  @type t :: %__MODULE__{}

  def new(id, opts) do
    limit = Keyword.get(opts, :tail_limit, 50)
    unless is_integer(limit) and limit > 0, do: raise(ArgumentError, "invalid tail limit")
    path = opts[:output_path]

    device =
      if path do
        File.mkdir_p!(Path.dirname(path))
        File.open!(path, [:write, :binary])
      end

    %__MODULE__{
      id: id,
      output_device: device,
      emit_output?: Keyword.get(opts, :emit_output?, true),
      prefix_output?: Keyword.get(opts, :prefix_output?, true),
      tail_limit: limit,
      tail_store: opts[:tail_store],
      tail_store_key: opts[:tail_store_key]
    }
  end

  def emit(state, data) do
    bytes = IO.iodata_to_binary(data)
    if state.output_device, do: :ok = IO.binwrite(state.output_device, bytes)
    consume(state, bytes)
  end

  defp consume(state, bytes) do
    case :binary.split(bytes, "\n") do
      [part, rest] -> state |> append(part) |> flush_line() |> consume(rest)
      [part] -> append(state, part)
    end
  end

  defp append(%{truncated?: true} = state, _part), do: state

  defp append(state, part) do
    room = @line_bytes - byte_size(state.buffer)
    size = min(room, byte_size(part))

    %{
      state
      | buffer: :binary.copy(state.buffer <> binary_part(part, 0, size)),
        truncated?: size < byte_size(part)
    }
  end

  def flush(%{buffer: "", truncated?: false} = state), do: state
  def flush(state), do: flush_line(state)

  defp flush_line(state) do
    line =
      if String.valid?(state.buffer),
        do: String.trim_trailing(state.buffer, "\r"),
        else: inspect(state.buffer, limit: 100)

    line = if state.truncated?, do: line <> " [line truncated]", else: line

    sequence = state.sequence + 1
    queue = :queue.in(line, state.tail_queue)
    queue = if state.tail_count == state.tail_limit, do: elem(:queue.out(queue), 1), else: queue

    if state.tail_store && not is_nil(state.tail_store_key) do
      :ets.insert(
        state.tail_store,
        {{state.tail_store_key, rem(sequence, state.tail_limit)}, sequence, line}
      )
    end

    if state.emit_output? do
      prefix = if state.prefix_output?, do: state.id <> " | ", else: ""
      IO.write(prefix <> line <> "\n")
    end

    %{
      state
      | buffer: "",
        truncated?: false,
        sequence: sequence,
        tail_queue: queue,
        tail_count: min(state.tail_count + 1, state.tail_limit)
    }
  end

  def tail(state), do: :queue.to_list(state.tail_queue)

  def tail_from_store(table, key) do
    table
    |> :ets.match_object({{key, :_}, :_, :_})
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 2))
  end

  def clear_store(table, key), do: :ets.match_delete(table, {{key, :_}, :_, :_})

  def close(state) do
    if state.output_device, do: File.close(state.output_device)
    %{state | output_device: nil}
  end
end
