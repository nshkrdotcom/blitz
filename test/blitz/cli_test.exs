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

  test "impact accepts released positional arguments and separates child flags" do
    assert {"test", ["--seed", "0"], impact, runner} =
             CLI.parse(
               ["test", "--force", "--blitz-memory-wait-timeout", "500", "--", "--seed", "0"],
               :impact
             )

    assert impact[:force]
    assert runner[:memory_wait_timeout] == 500
    assert_raise Mix.Error, fn -> CLI.parse(["test", "--seed", "0"], :impact) end

    assert {"test", ["test/demo_test.exs", "--seed", "0"], options, []} =
             CLI.parse(["test", "test/demo_test.exs", "--no-force", "--", "--seed", "0"], :impact)

    assert options[:force] == false

    assert {"test", [], options, []} =
             CLI.parse(["test", "--dry-run=false", "--no-explain"], :impact)

    assert options[:dry_run] == false
    assert options[:explain] == false
  end

  test "execution and admission deadlines remain separate options" do
    assert {"test", ["--seed", "0"], impact, runner} =
             CLI.parse(
               [
                 "test",
                 "--base",
                 "main",
                 "--head",
                 "HEAD",
                 "--retention",
                 "audit",
                 "--blitz-timeout",
                 "5000",
                 "--blitz-memory-wait-timeout",
                 "250",
                 "--",
                 "--seed",
                 "0"
               ],
               :impact
             )

    assert impact[:base] == "main"
    assert impact[:head] == "HEAD"
    assert impact[:retention] == "audit"
    assert runner[:timeout] == 5000
    assert runner[:memory_wait_timeout] == 250
  end

  test "Impact accepts nonnegative automatic retention limits" do
    assert {"test", [], impact, []} =
             CLI.parse(
               ["test", "--keep-per-task", "2", "--keep-manifests=0"],
               :impact
             )

    assert impact[:keep_per_task] == 2
    assert impact[:keep_manifests] == 0

    assert {"test", [], unlimited, []} =
             CLI.parse(
               ["test", "--keep-per-task=infinity", "--keep-manifests", "infinity"],
               :impact
             )

    assert unlimited[:keep_per_task] == :infinity
    assert unlimited[:keep_manifests] == :infinity
    assert_raise Mix.Error, fn -> CLI.parse(["test", "--keep-per-task=-1"], :impact) end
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
