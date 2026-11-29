defmodule Blitz.Bench.Measurement do
  @moduledoc false

  # Sample only the invocation, excluding fixture setup and proof.
  def start do
    if path = System.get_env("BLITZ_MEASURE_CHANNEL") do
      pending = Path.join(path, "ready.tmp")
      File.write!(pending, System.pid())
      File.rename!(pending, Path.join(path, "ready"))
      await(Path.join(path, "go"))
    end
  end

  def stop do
    if path = System.get_env("BLITZ_MEASURE_CHANNEL") do
      File.write!(Path.join(path, "returned"), "returned\n")
      await(Path.join(path, "measured"))
    end
  end

  defp await(path) do
    deadline = System.monotonic_time(:millisecond) + 30_000
    await(path, deadline)
  end

  defp await(path, deadline) do
    unless File.regular?(path) do
      if System.monotonic_time(:millisecond) >= deadline,
        do: raise("measurement controller unavailable")

      Process.sleep(5)
      await(path, deadline)
    end
  end
end
