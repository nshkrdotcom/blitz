defmodule Blitz.Bench.Measurement do
  @moduledoc false

  # Controller is outside the charged workload scope. Setup and proof are
  # deliberately outside the reset/read handshake.
  def start do
    if path = System.get_env("BLITZ_MEASURE_CHANNEL") do
      File.write!(Path.join(path, "ready"), System.pid())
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
