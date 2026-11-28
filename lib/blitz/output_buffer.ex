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
    tail_count: 0,
    sequence: 0,
    output_chunks: 0,
    output_bytes: 0,
    output_lines: 0,
    output_emit_us: 0,
    output_io_us: 0,
    tail_queue: {[], []}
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
    started = now()
    bytes = IO.iodata_to_binary(data)

    state = %{
      state
      | output_chunks: state.output_chunks + 1,
        output_bytes: state.output_bytes + byte_size(bytes)
    }

    store_metrics(state)

    state =
      if state.output_device do
        io_started = now()
        :ok = IO.binwrite(state.output_device, bytes)
        %{state | output_io_us: state.output_io_us + elapsed(io_started)}
      else
        state
      end

    state = consume(state, bytes)
    state = %{state | output_emit_us: state.output_emit_us + elapsed(started)}
    store_metrics(state)
  end

  defp consume(state, bytes) do
    case :binary.match(bytes, "\n") do
      {offset, 1} ->
        part = binary_part(bytes, 0, offset)
        rest = binary_part(bytes, offset + 1, byte_size(bytes) - offset - 1)
        state |> append(part) |> flush_line() |> consume(rest)

      :nomatch ->
        append(state, bytes)
    end
  end

  defp append(%{truncated?: true} = state, _part), do: state

  defp append(state, part) do
    room = @line_bytes - byte_size(state.buffer)
    size = min(room, byte_size(part))
    # A bounded partial must not retain the parent of a multi-megabyte port chunk.
    buffer = :erlang.iolist_to_binary([state.buffer, binary_part(part, 0, size)])
    %{state | buffer: buffer, truncated?: size < byte_size(part)}
  end

  def flush(%{buffer: "", truncated?: false} = state), do: state

  def flush(state) do
    started = now()
    state = flush_line(state)
    state = %{state | output_emit_us: state.output_emit_us + elapsed(started)}
    store_metrics(state)
  end

  defp flush_line(state) do
    line = state.buffer |> safe_text() |> String.trim_trailing("\r")
    line = if state.truncated?, do: line <> " [line truncated]", else: line

    sequence = state.sequence + 1
    queue = :queue.in(line, state.tail_queue)

    queue =
      if state.tail_count == state.tail_limit,
        do: queue |> :queue.out() |> elem(1),
        else: queue

    if state.tail_store && not is_nil(state.tail_store_key) do
      :ets.insert(
        state.tail_store,
        {{state.tail_store_key, rem(sequence, state.tail_limit)}, sequence, line}
      )
    end

    io_us =
      if state.emit_output? do
        prefix = if state.prefix_output?, do: state.id <> " | ", else: ""
        # Keep one synchronous IO request per line, including a final partial.
        started = now()
        IO.write(prefix <> line <> "\n")
        elapsed(started)
      else
        0
      end

    %{
      state
      | buffer: "",
        truncated?: false,
        sequence: sequence,
        output_lines: state.output_lines + 1,
        output_io_us: state.output_io_us + io_us,
        tail_queue: queue,
        tail_count: min(state.tail_count + 1, state.tail_limit)
    }
    |> store_metrics()
  end

  def safe_text(bytes) when is_binary(bytes) do
    if String.valid?(bytes), do: bytes, else: inspect(bytes, limit: 100)
  end

  def tail(state), do: :queue.to_list(state.tail_queue)

  def tail_from_store(table, key) do
    table
    |> :ets.match_object({{key, :_}, :_, :_})
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 2))
  end

  # One additional ETS row per command retains the last completed observations
  # if its worker crashes. In-flight IO/emit duration is deliberately not guessed.
  def metrics(state) do
    Map.take(state, [:output_chunks, :output_bytes, :output_lines, :output_emit_us, :output_io_us])
  end

  def metrics_from_store(nil, _key), do: metrics(%__MODULE__{})

  def metrics_from_store(table, key) do
    case :ets.lookup(table, {:blitz_output_metrics, key}) do
      [{_key, metrics}] -> metrics
      [] -> metrics(%__MODULE__{})
    end
  end

  defp store_metrics(state) do
    if state.tail_store && not is_nil(state.tail_store_key),
      do:
        :ets.insert(
          state.tail_store,
          {{:blitz_output_metrics, state.tail_store_key}, metrics(state)}
        )

    state
  end

  def clear_store(table, key) do
    :ets.match_delete(table, {{key, :_}, :_, :_})
    :ets.delete(table, {:blitz_output_metrics, key})
  end

  def close(state) do
    if state.output_device, do: File.close(state.output_device)
    %{state | output_device: nil}
  end

  defp now, do: System.monotonic_time(:microsecond)
  defp elapsed(started), do: max(0, now() - started)
end
