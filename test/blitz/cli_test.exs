defmodule Blitz.CLITest do
  use ExUnit.Case, async: true

  alias Blitz.CLI

  test "plain workspace preserves child token order around reserved switches" do
    assert {"test", ["--seed", "0", "--strict"], [], [budget: [cpu: 2]]} =
             CLI.parse(["test", "--seed", "0", "--blitz-cpu", "2", "--strict"], :workspace)
  end

  test "literal separator forwards the complete suffix verbatim" do
    assert {"test", ["--blitz-cpu", "9", "--", "--seed", "0"], _, runner} =
             CLI.parse(
               ["--blitz-cpu=2", "test", "--", "--blitz-cpu", "9", "--", "--seed", "0"],
               :impact
             )

    assert runner[:budget] == [cpu: 2]
  end

  test "impact accepts options before the task and last occurrence wins" do
    {task, args, opts, runner} =
      CLI.parse(
        [
          "--dry-run",
          "--blitz-cpu=1",
          "test",
          "--force",
          "--blitz-cpu",
          "3",
          "--no-blitz-fail-fast",
          "--blitz-timeout=infinity",
          "--",
          "--seed",
          "0"
        ],
        :impact
      )

    assert task == "test"
    assert args == ["--seed", "0"]
    assert opts[:dry_run]
    assert opts[:force]
    assert runner[:budget] == [cpu: 3]
    assert runner[:timeout] == :infinity
    refute runner[:fail_fast?]
  end

  test "impact rejects typos and extra positionals before execution" do
    for args <- [
          ["test", "--dry-rn"],
          ["--forse", "test"],
          ["test", "extra"],
          ["test", "--strict"],
          ["test", "--seed", "0"]
        ] do
      assert_raise Mix.Error, fn -> CLI.parse(args, :impact) end
    end
  end

  test "both parsers reject invalid reserved switches and missing values" do
    for mode <- [:workspace, :impact],
        args <- [
          ["test", "--blitz-workers", "2"],
          ["test", "--no-blitz-unknown"],
          ["test", "--blitz-cpu", "--blitz-announce"],
          ["test", "--blitz-cpu=0"],
          ["test", "--blitz-memory-mib=-1"],
          ["test", "--blitz-timeout=0"],
          ["test", "--blitz-diagnostics=noisy"],
          ["test", "--blitz-announce=false"],
          []
        ] do
      assert_raise Mix.Error, fn -> CLI.parse(args, mode) end
    end
  end

  test "zero empty-memory wait and all documented booleans are accepted" do
    {"test", [], [], opts} =
      CLI.parse(
        [
          "test",
          "--blitz-memory-wait-timeout",
          "0",
          "--no-blitz-announce",
          "--no-blitz-emit-output",
          "--no-blitz-prefix-output",
          "--blitz-elastic-cpu"
        ],
        :workspace
      )

    assert opts[:memory_wait_timeout] == 0
    assert opts[:elastic_cpu?]
    refute opts[:announce?]
    refute opts[:emit_output?]
    refute opts[:prefix_output?]
  end

  test "removed retention is rejected and a later separator remains a child token" do
    assert_raise Mix.Error, fn -> CLI.parse(["test", "--retention", "audti"], :impact) end

    assert_raise Mix.Error, fn -> CLI.parse(["test", "--retention=audit"], :impact) end

    assert {"test", ["--", "--forse"], [], []} =
             CLI.parse(["test", "--", "--", "--forse"], :impact)
  end
end
