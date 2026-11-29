defmodule Blitz.TestSupport.DependencyFixture do
  @moduledoc false

  import ExUnit.Assertions
  alias Blitz.Command
  alias Blitz.TestSupport.Fixture

  def release_snapshots(0, _width), do: :ok

  def release_snapshots(remaining, width) do
    batch =
      for _index <- 1..min(remaining, width) do
        assert_receive {:file_snapshot_started, pid, _root}, 30_000
        pid
      end

    Enum.each(batch, &send(&1, :release_snapshot))
    release_snapshots(remaining - length(batch), width)
  end

  def scope(root, options \\ []) do
    Map.merge(
      %{
        root: root,
        env: "test",
        target: "host",
        deps_path: Path.join(root, "deps"),
        lockfile: Path.join(root, "mix.lock"),
        only: nil,
        acquisition?: false,
        declarations_hash: "same"
      },
      Map.new(options)
    )
  end

  def hex_lock(app, dependencies),
    do:
      {:hex, app, "1.0.0", String.duplicate("a", 64), [:mix], dependencies, "hexpm",
       String.duplicate("b", 64)}

  def required_apps(inspection),
    do: inspection["materialization"]["required"] |> Enum.map(& &1["app"]) |> Enum.sort()

  defdelegate git!(root, args), to: Fixture

  def fixture(root, path, deps, opts \\ []) do
    directory = Path.join(root, path)
    File.mkdir_p!(Path.join(directory, "lib"))
    File.write!(Path.join(directory, "lib/value.ex"), "defmodule Value do\nend\n")

    File.write!(Path.join(directory, "mix.exs"), """
    defmodule #{Keyword.get(opts, :module, Macro.camelize(Path.basename(path) |> String.replace(" ", "_")))}.MixProject do
      use Mix.Project
      def project do
        [app: #{inspect(String.to_atom(Path.basename(path) |> String.replace(" ", "_")))}, version: "1.0.0", #{Keyword.get(opts, :extra, "")}
         deps: #{inspect(deps)}]
      end
      def application, do: raise("application callback invoked")
    end
    """)
  end

  def command(root, project, env \\ "test") do
    bin = Path.expand("../../bin", to_string(:code.lib_dir(:mix)))
    executable = Path.join(bin, "mix")
    path = bin <> ":" <> (System.get_env("PATH") || "")

    Command.new(%{
      id: project,
      command: executable,
      args: ["test"],
      cd: Path.join(root, project),
      env: [{"MIX_ENV", env}, {"PATH", path}] ++ Fixture.child_env()
    })
  end

  def workspace(root, projects) do
    Blitz.MixWorkspace.load!(
      root: root,
      projects: projects,
      tasks: [test: [args: ["test"], mix_env: "test"], deps_get: [args: ["deps.get"]]]
    )
  end
end
