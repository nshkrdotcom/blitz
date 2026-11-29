defmodule Blitz.TestSupport.Fixture do
  @moduledoc false

  import ExUnit.Assertions

  # Unique across BEAM instances as well as concurrent ExUnit cases. Never
  # delete a directory we did not create (including a previous failed run).
  def directory!(label \\ "fixture") do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
    path = Path.join(System.tmp_dir!(), "blitz-#{label}-#{suffix}")
    File.mkdir!(path)
    path
  end

  def temporary!(label \\ "fixture") do
    root = directory!(label)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  def with_directory(label, fun) do
    root = directory!(label)

    try do
      fun.(root)
    after
      File.rm_rf!(root)
    end
  end

  # Prevent user Git configuration, hooks, signing, or inherited Git worktree
  # settings from modifying fixtures or affecting their meaning.
  def git!(root, args) do
    {output, status} =
      System.cmd(
        "git",
        ["-C", root, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false" | args],
        stderr_to_stdout: true,
        env: [
          {"GIT_CONFIG_NOSYSTEM", "1"},
          {"GIT_CONFIG_GLOBAL", "/dev/null"},
          {"GIT_CONFIG_COUNT", nil},
          {"GIT_DIR", nil},
          {"GIT_WORK_TREE", nil},
          {"GIT_INDEX_FILE", nil},
          {"GIT_COMMON_DIR", nil},
          {"GIT_OBJECT_DIRECTORY", nil},
          {"GIT_ALTERNATE_OBJECT_DIRECTORIES", nil}
        ]
      )

    assert status == 0, output
    output
  end

  def init_git!(root) do
    git!(root, ["init", "--quiet"])
    git!(root, ["config", "user.email", "test@example.invalid"])
    git!(root, ["config", "user.name", "Blitz Test"])
    git!(root, ["config", "core.excludesFile", "/dev/null"])
    git!(root, ["add", "--all"])
    git!(root, ["commit", "--quiet", "-m", "fixture"])
  end

  # The fixture child does not need one scheduler per core on the host. This
  # is explicit test-only process configuration, never a production default.
  def child_env, do: [{"ERL_FLAGS", "+S 2:2 +SDcpu 1 +SDio 1 +A 2"}]
end
