defmodule Blitz.Examples.Fixture do
  @moduledoc false

  def create!(root, blitz_source, opts \\ []) do
    File.mkdir_p!(root)
    remote? = Keyword.get(opts, :remote?, true)
    remote = if remote?, do: remote!(root)

    remote_dep =
      if remote,
        do: ", {:fixture_remote, git: #{inspect(remote.path)}, ref: #{inspect(remote.commit)}}",
        else: ""

    remote_call = if remote, do: "FixtureRemote.increment()", else: "1"

    # Acquisition writes can revoke downstream evidence. This demonstration
    # explicitly orders dependencies before their consumers.
    projects = ["apps/bravo", "apps/alpha"]
    config = [root: root, projects: projects, tasks: tasks()]

    write!(root, "mix.exs", """
    defmodule BlitzExampleWorkspace.MixProject do
      use Mix.Project
      def project do
        [app: :blitz_example_workspace, version: "0.1.0", elixir: "~> 1.18",
         deps: [{:blitz, path: #{inspect(blitz_source)}, runtime: false}],
         blitz_workspace: [root: __DIR__, projects: #{inspect(projects)},
           tasks: #{inspect(tasks(), pretty: true, limit: :infinity)}]]
      end
    end
    """)

    project!(root, "bravo", "[]", "def answer, do: 41", "assert Bravo.answer() == 41")

    project!(
      root,
      "alpha",
      "[{:bravo, path: \"../bravo\"}#{remote_dep}]",
      "def answer, do: Bravo.answer() + #{remote_call}",
      "assert Alpha.answer() == 42"
    )

    write!(root, ".formatter.exs", "[inputs: [\"mix.exs\"]]\n")

    if Keyword.get(opts, :format?, true) do
      Enum.each([root, Path.join(root, "apps/alpha"), Path.join(root, "apps/bravo")], fn dir ->
        command!("mix", ["format"], cd: dir)
      end)
    end

    %{root: root, config: config, remote: remote, projects: projects, source: blitz_source}
  end

  def tasks do
    [
      deps_get: [args: ["deps.get"], preflight?: false],
      format: [args: ["format", "--check-formatted"]],
      compile: [args: ["compile", "--warnings-as-errors"]],
      test: [args: ["test", "--seed", "0"], mix_env: "test"]
    ]
  end

  def command!(executable, args, opts \\ []) do
    executable = System.find_executable(executable) || raise "missing executable #{executable}"
    {output, status} = System.cmd(executable, args, Keyword.put(opts, :stderr_to_stdout, true))
    IO.binwrite(output)

    if status != 0,
      do: raise("#{Path.basename(executable)} #{Enum.join(args, " ")} failed (#{status})")

    output
  end

  def write!(root, relative, contents) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
  end

  def snapshot(root) do
    if File.dir?(root) do
      root
      |> Path.join("**/*")
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&File.regular?/1)
      |> Map.new(fn path ->
        {Path.relative_to(path, root), :crypto.hash(:sha256, File.read!(path))}
      end)
    else
      %{}
    end
  end

  defp project!(root, name, deps, body, assertion) do
    module = String.capitalize(name)
    dir = "apps/" <> name

    write!(root, dir <> "/mix.exs", """
    defmodule #{module}.MixProject do
      use Mix.Project
      def project, do: [app: :#{name}, version: "0.1.0", elixir: "~> 1.18", deps: #{deps}]
    end
    """)

    write!(root, dir <> "/lib/#{name}.ex", "defmodule #{module} do\n  #{body}\nend\n")
    write!(root, dir <> "/test/test_helper.exs", "ExUnit.start()\n")

    write!(root, dir <> "/test/#{name}_test.exs", """
    defmodule #{module}Test do
      use ExUnit.Case, async: true
      test "actual local dependency behavior" do
        #{assertion}
      end
    end
    """)

    write!(root, dir <> "/README.md", "# #{module}\n\nA disposable actual Mix project.\n")

    write!(
      root,
      dir <> "/.formatter.exs",
      "[inputs: [\"mix.exs\", \"{lib,test}/**/*.{ex,exs}\"]]\n"
    )
  end

  defp remote!(root) do
    path = Path.join(root, "local-git-dependency")

    write!(path, "mix.exs", """
    defmodule FixtureRemote.MixProject do
      use Mix.Project
      def project, do: [app: :fixture_remote, version: "0.1.0", deps: []]
    end
    """)

    write!(
      path,
      "lib/fixture_remote.ex",
      "defmodule FixtureRemote do\n  def increment, do: 1\nend\n"
    )

    command!("git", ["init", "--quiet"], cd: path)
    command!("git", ["add", "mix.exs", "lib"], cd: path)

    command!(
      "git",
      [
        "-c",
        "user.name=Blitz Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "-c",
        "commit.gpgsign=false",
        "commit",
        "--quiet",
        "-m",
        "Create local dependency fixture"
      ],
      cd: path,
      env: [
        {"GIT_AUTHOR_DATE", "2026-11-28T00:00:00+0000"},
        {"GIT_COMMITTER_DATE", "2026-11-28T00:00:00+0000"}
      ]
    )

    commit = command!("git", ["rev-parse", "HEAD"], cd: path) |> String.trim()
    %{path: path, commit: commit}
  end
end
