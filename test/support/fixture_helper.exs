defmodule Blitz.TestSupport.Fixture do
  @moduledoc false

  import ExUnit.Assertions

  def setup_dir(%{private_dir: true}) do
    root = create_dir!()
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(root) end)
    {:ok, tmp_dir: root}
  end

  def setup_dir(_), do: :ok

  def create_dir! do
    root =
      Path.join(
        System.tmp_dir!(),
        "blitz-test-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir!(root)
    File.chmod!(root, 0o700)
    root
  end

  def with_dir(fun) do
    root = create_dir!()

    try do
      fun.(root)
    after
      File.rm_rf!(root)
    end
  end

  def git!(root, args) do
    {output, status} =
      System.cmd(
        "git",
        ["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-C", root | args],
        env: [
          {"GIT_DIR", nil},
          {"GIT_WORK_TREE", nil},
          {"GIT_INDEX_FILE", nil},
          {"GIT_COMMON_DIR", nil}
        ],
        stderr_to_stdout: true
      )

    assert status == 0, output
    output
  end
end
