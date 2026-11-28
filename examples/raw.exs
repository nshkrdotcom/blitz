defmodule Blitz.Examples.Raw do
  def run do
    executable = System.find_executable("elixir") || raise "elixir is required"
    root = Path.join(System.tmp_dir!(), "blitz-raw-example-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    try do
      stages = [
        %{
          commands: [
            command(executable, root, "alpha", "first"),
            command(executable, root, "bravo", "first")
          ]
        },
        %{commands: [command(executable, root, "alpha", "second")]}
      ]

      [first, second] = Blitz.run!(stages, announce?: false, emit_output?: false)
      require!(Enum.map(first, & &1.id) == ["alpha", "bravo"], "input result order changed")
      require!(Enum.map(second, & &1.id) == ["alpha"], "same-ID second stage missing")

      require!(
        File.read!(Path.join(root, "alpha.state")) == "first\nsecond\n",
        "same-ID order changed"
      )

      require!(
        File.read!(Path.join(root, "bravo.state")) == "first\n",
        "independent project missing"
      )

      require!(
        File.read!(Path.join(root, "alpha-second.log")) == "\e[32malpha second\e[0m\n",
        "raw ANSI log bytes changed"
      )

      failure =
        Blitz.command(
          id: "controlled-failure",
          command: executable,
          args: ["-e", "System.halt(7)"]
        )

      {:error, error, [[result]]} =
        Blitz.run([%{commands: [failure]}], announce?: false, emit_output?: false)

      require!(
        result.exit_code == 7 and length(error.failures) == 1,
        "exact child failure was not retained"
      )

      IO.puts("Raw example passed: independent IDs, same-ID order, exact logs and exit status")
    after
      File.rm_rf!(root)
    end
  end

  defp command(executable, root, id, phase) do
    script = """
    [path, id, phase] = System.argv()
    if phase == "second" and File.read!(path) != "first\\n", do: raise("predecessor did not finish")
    File.write!(path, phase <> "\\n", [:append])
    IO.write("\\e[32m" <> id <> " " <> phase <> "\\e[0m\\n")
    """

    Blitz.command(
      id: id,
      command: executable,
      args: ["-e", script, "--", Path.join(root, id <> ".state"), id, phase],
      output_path: Path.join(root, id <> "-" <> phase <> ".log")
    )
  end

  defp require!(true, _message), do: :ok
  defp require!(false, message), do: raise(message)
end

Blitz.Examples.Raw.run()
