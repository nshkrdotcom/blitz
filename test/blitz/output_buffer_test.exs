defmodule Blitz.OutputBufferTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  alias Blitz.OutputBuffer

  test "queue and crash ring retain exactly the last fifty lines per command" do
    table = :ets.new(:tail_slots, [:set, :public])
    first = OutputBuffer.new("first", emit_output?: false, tail_store: table, tail_store_key: 1)
    first = Enum.reduce(1..150, first, &OutputBuffer.emit(&2, "line #{&1}\n"))
    expected = Enum.map(101..150, &"line #{&1}")
    assert OutputBuffer.tail(first) == expected
    assert OutputBuffer.tail_from_store(table, 1) == expected
    second = OutputBuffer.new("second", emit_output?: false, tail_store: table, tail_store_key: 2)
    second = OutputBuffer.emit(second, "other\n")
    assert OutputBuffer.tail(second) == ["other"]
    assert length(:ets.match_object(table, {{1, :_}, :_, :_})) == 50
    assert length(:ets.match_object(table, {{2, :_}, :_, :_})) == 1
    assert OutputBuffer.metrics_from_store(table, 1).output_lines == 150
    assert OutputBuffer.metrics_from_store(table, 2).output_lines == 1
    assert :ets.info(table, :size) == 53
    OutputBuffer.clear_store(table, 1)
    assert :ets.info(table, :size) == 2
    assert OutputBuffer.tail_from_store(table, 1) == []
    assert OutputBuffer.metrics_from_store(table, 1).output_bytes == 0
    OutputBuffer.clear_store(table, 2)
    assert :ets.info(table, :size) == 0
    :ets.delete(table)
  end

  test "output metrics count raw chunks, bytes and final lines without changing IO" do
    table = :ets.new(:output_metrics, [:set, :public])
    path = Path.join(System.tmp_dir!(), "blitz-metrics-#{System.unique_integer([:positive])}.log")
    on_exit(fn -> File.rm(path) end)
    first = "one\r\ntwo\n"
    second = ["\e[31m", "partial\e[0m"]
    raw = first <> IO.iodata_to_binary(second)

    output =
      capture_io(fn ->
        state =
          OutputBuffer.new("metrics", output_path: path, tail_store: table, tail_store_key: 7)

        state = state |> OutputBuffer.emit(first) |> OutputBuffer.emit(second)
        assert OutputBuffer.metrics(state).output_lines == 2
        state = OutputBuffer.flush(state)
        OutputBuffer.close(state)
        metrics = OutputBuffer.metrics(state)
        assert metrics.output_chunks == 2
        assert metrics.output_bytes == byte_size(raw)
        assert metrics.output_lines == 3
        assert is_integer(metrics.output_emit_us) and metrics.output_emit_us >= 0
        assert is_integer(metrics.output_io_us) and metrics.output_io_us >= 0
        assert metrics.output_emit_us >= metrics.output_io_us
        assert OutputBuffer.metrics_from_store(table, 7) == metrics
        assert OutputBuffer.metrics(OutputBuffer.flush(state)) == metrics
      end)

    assert output == "metrics | one\nmetrics | two\nmetrics | \e[31mpartial\e[0m\n"
    assert File.read!(path) == raw
    OutputBuffer.clear_store(table, 7)
    assert :ets.info(table, :size) == 0
    :ets.delete(table)
  end

  test "overlong newline-free data bounds retained partial and flushes a marked tail" do
    state = OutputBuffer.new("long", emit_output?: false)

    state =
      Enum.reduce(1..100, state, fn _, acc ->
        OutputBuffer.emit(acc, String.duplicate("x", 20_000))
      end)

    assert byte_size(state.buffer) == 16_384
    assert :binary.referenced_byte_size(state.buffer) <= 16_384
    assert state.truncated?
    assert OutputBuffer.metrics(state).output_bytes == 2_000_000
    assert OutputBuffer.metrics(state).output_chunks == 100
    assert OutputBuffer.metrics(state).output_lines == 0
    [line] = state |> OutputBuffer.flush() |> OutputBuffer.tail()
    assert line == String.duplicate("x", 16_384) <> " [line truncated]"
  end

  test "CRLF, final partial, ANSI and invalid UTF-8 preserve raw log bytes" do
    path = Path.join(System.tmp_dir!(), "blitz-raw-#{System.unique_integer([:positive])}.log")
    on_exit(fn -> File.rm(path) end)
    raw = "first\r\n\e[31mred\e[0m\n" <> <<255, 0>> <> "\nlast"
    state = OutputBuffer.new("bytes", emit_output?: false, output_path: path)
    state = state |> OutputBuffer.emit(raw) |> OutputBuffer.flush()
    OutputBuffer.close(state)
    assert File.read!(path) == raw
    assert ["first", "\e[31mred\e[0m", invalid, "last"] = OutputBuffer.tail(state)
    assert String.valid?(invalid)
    assert invalid == OutputBuffer.safe_text(<<255, 0>>)
  end

  test "quiet affects display only and actual ANSI emitted by the child is unchanged" do
    output =
      capture_io(fn ->
        buffer = OutputBuffer.new("color", emit_output?: true)
        buffer = OutputBuffer.emit(buffer, "\e[32mgreen\e[0m\n")
        assert OutputBuffer.tail(buffer) == ["\e[32mgreen\e[0m"]
      end)

    assert output == "color | \e[32mgreen\e[0m\n"

    assert capture_io(fn ->
             assert ["same"] ==
                      OutputBuffer.new("quiet", emit_output?: false)
                      |> OutputBuffer.emit("same\n")
                      |> OutputBuffer.tail()
           end) == ""
  end

  test "multiple lines in one chunk and final partial each use one synchronous IO request" do
    owner = self()
    relay = spawn_link(fn -> relay(owner) end)

    task =
      Task.async(fn ->
        Process.group_leader(self(), relay)

        OutputBuffer.new("gate", [])
        |> OutputBuffer.emit("one\ntwo\npartial")
        |> OutputBuffer.flush()
      end)

    for expected <- ["gate | one\n", "gate | two\n", "gate | partial\n"] do
      assert_receive {:line_request, ^relay, from, reply_as, ^expected}, 30_000
      send(from, {:io_reply, reply_as, :ok})
    end

    state = Task.await(task, 30_000)
    assert OutputBuffer.tail(state) == ["one", "two", "partial"]
    send(relay, :stop)
  end

  defp relay(owner) do
    receive do
      {:io_request, from, reply_as, {:put_chars, :unicode, chars}} ->
        send(owner, {:line_request, self(), from, reply_as, IO.iodata_to_binary(chars)})
        relay(owner)

      {:io_request, from, reply_as, {:put_chars, :unicode, module, function, args}} ->
        chars = apply(module, function, args)
        send(owner, {:line_request, self(), from, reply_as, IO.iodata_to_binary(chars)})
        relay(owner)

      :stop ->
        :ok
    end
  end
end
