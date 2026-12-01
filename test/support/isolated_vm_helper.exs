defmodule Blitz.TestSupport.IsolatedVM do
  @moduledoc false

  import ExUnit.Assertions

  # Only tests which actually require a different VM-wide environment use a
  # child VM. Cap fixture schedulers, not the production runner or test suite.
  def executable, do: System.find_executable("elixir") || raise("elixir not on PATH")

  def args(args) do
    ebin = Blitz |> :code.which() |> Path.dirname()
    ["--erl", "+S 2:2 +SDcpu 1 +SDio 1", "-pa", ebin | args]
  end

  def run!(source, bindings \\ [], options \\ []) do
    code = """
    Mix.start()
    Mix.env(:test)
    Application.ensure_all_started(:crypto)
    Application.ensure_all_started(:ex_unit)
    Code.eval_string(#{inspect("import ExUnit.Assertions\nimport ExUnit.CaptureIO\n" <> source)},
      #{inspect(bindings, limit: :infinity, printable_limit: :infinity)})
    """

    {output, status} =
      System.cmd(
        executable(),
        args(["-e", code]),
        Keyword.put_new(options, :stderr_to_stdout, true)
      )

    assert status == 0, "isolated VM failed (#{status}):\n#{output}"
    output
  end
end
