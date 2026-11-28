defmodule Blitz.Bench.Job do
  def run do
    {opts, [], []} =
      OptionParser.parse(System.argv(),
        strict: [
          kind: :string,
          marker: :string,
          id: :string,
          seed: :integer,
          iterations: :integer,
          delay_ms: :integer,
          allocation_mib: :integer
        ]
      )

    seed = Keyword.fetch!(opts, :seed)
    kind = Keyword.fetch!(opts, :kind)
    marker = Keyword.fetch!(opts, :marker)
    File.mkdir_p!(Path.dirname(marker))
    result = work(kind, opts)
    receipt = Map.merge(result, %{id: opts[:id], kind: kind, seed: seed, status: "completed"})
    File.write!(marker, JSON.encode!(receipt) <> "\n")
    IO.puts("completed #{opts[:id]} #{kind}")
  end

  defp work("cpu", opts) do
    initial = Integer.to_string(opts[:seed])

    digest =
      Enum.reduce(1..opts[:iterations], initial, fn _, acc -> :crypto.hash(:sha256, acc) end)

    %{iterations: opts[:iterations], digest: Base.encode16(digest, case: :lower)}
  end

  defp work("io", opts) do
    path = opts[:marker] <> ".data"
    chunk = :binary.copy(<<rem(opts[:seed], 256)>>, 65_536)
    File.write!(path, :binary.copy(chunk, 16))
    bytes = File.read!(path)
    Process.sleep(opts[:delay_ms])
    File.rm!(path)

    %{
      bytes_written: byte_size(bytes),
      bytes_read: byte_size(bytes),
      digest: Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
    }
  end

  defp work("memory", opts) do
    # Delay allocation and retain the bytes until the second interval. This is
    # intentionally bounded and does not attempt to provoke a host OOM.
    Process.sleep(opts[:delay_ms])
    bytes = :binary.copy(<<rem(opts[:seed], 256)>>, opts[:allocation_mib] * 1024 * 1024)
    Process.sleep(opts[:delay_ms])
    digest = :crypto.hash(:sha256, bytes)
    %{allocated_bytes: byte_size(bytes), digest: Base.encode16(digest, case: :lower)}
  end
end

Blitz.Bench.Job.run()
