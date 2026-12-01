defmodule Blitz.CLITest do
  use ExUnit.Case, async: true
  alias Blitz.CLI

  test "workspace runner switches preserve child argv" do
    assert {"test", ["--seed", "0", "--", "--blitz-cpu"], [], runner} =
             CLI.parse(
               ["test", "--seed", "0", "--blitz-cpu=1.5", "--", "--", "--blitz-cpu"],
               :workspace
             )

    assert runner[:budget] == [cpu: 1.5]
  end

  test "impact requires child args after the separator" do
    assert {"test", ["--seed", "0"], impact, runner} =
             CLI.parse(
               ["test", "--force", "--blitz-memory-wait-timeout", "500", "--", "--seed", "0"],
               :impact
             )

    assert impact[:force]
    assert runner[:memory_wait_timeout] == 500
    assert_raise Mix.Error, fn -> CLI.parse(["test", "--seed", "0"], :impact) end
  end

  test "unknown Blitz switches, missing values and invalid budgets are rejected" do
    for args <- [
          ["test", "--blitz-workers", "2"],
          ["test", "--blitz-cpu", "0"],
          ["test", "--blitz-timeout"],
          ["test", "--blitz-announce=false"]
        ] do
      assert_raise Mix.Error, fn -> CLI.parse(args, :workspace) end
    end

    assert_raise ArgumentError, fn -> Blitz.run([], budget: [cpu: 0]) end
  end
end
