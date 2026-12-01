defmodule Blitz.ImpactLifecycleTest do
  use ExUnit.Case, async: true

  setup context do
    Blitz.TestSupport.Fixture.setup_dir(context)
  end

  import Blitz.TestSupport.ImpactFixture

  alias Blitz.MixWorkspace
  alias Blitz.MixWorkspace.DependencyState
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestSupport.CommandGate, as: Gate

  @runner [announce?: false, emit_output?: false, budget: [cpu: 1]]

  @tag :private_dir
  test "planned acquisition is omitted if preceding work makes discovery unknown", %{
    tmp_dir: root
  } do
    project!(root, "demo", ~s([{:missing, "~> 1.0"}]))
    File.mkdir_p!(Path.join(root, ".blitz"))

    config =
      Keyword.put(workspace(root), :tasks,
        deps_get: [args: ["deps.get"], read_only?: true],
        mutate: [args: ["mutate"], preflight?: false, read_only?: false],
        compile: [args: ["compile"], read_only?: true]
      )

    mapper = fn command ->
      script =
        case hd(command.args) do
          "mutate" -> "printf 'raise \"unknown project\"\n' >> mix.exs"
          "deps.get" -> "touch .blitz/acquired"
          "compile" -> "touch .blitz/compiled"
        end

      %{command | command: "sh", args: ["-c", script]}
    end

    source = File.read!(Path.join(root, "mix.exs"))

    for force <- [false, true] do
      File.write!(Path.join(root, "mix.exs"), source)
      File.rm(Path.join(root, ".blitz/compiled"))

      assert [%{selected: 1}, %{selected: 1, skipped: 1}] =
               Impact.run_many!(config, [:mutate, :compile],
                 runner: @runner,
                 command_mapper: mapper,
                 force: force
               )

      refute File.exists?(Path.join(root, ".blitz/acquired"))
      assert File.exists?(Path.join(root, ".blitz/compiled"))
      assert Path.wildcard(Path.join(root, ".blitz/state/states/*.json")) == []
    end
  end

  @tag :private_dir
  test "dynamic discovery is bounded even when project evaluation never returns", %{tmp_dir: root} do
    project!(root, "demo")
    marker = Path.join(root, "inspection-started")

    File.write!(
      Path.join(root, "mix.exs"),
      """
      File.touch!(#{inspect(marker)})
      receive do
          :continue -> :ok
        end
      """,
      [:append]
    )

    ordinary = without_preflight(workspace(root))
    plan = Impact.plan(ordinary, :compile, [], runner: [timeout: 5_000, emit_output?: false])
    assert File.exists?(marker)
    [%{decisions: [decision]}] = plan.stages
    assert decision.decision == :run
    refute decision.known?
    refute decision.reusable?
  end

  @tag :private_dir
  test "noisy dynamic discovery has a bounded output and waiting budget", %{tmp_dir: root} do
    project!(root, "demo")
    marker = Path.join(root, "inspection-started")
    path = Path.join(root, "mix.exs")

    File.write!(path, "\nFile.touch!(#{inspect(marker)})\nIO.write(\"small output\")\n", [:append])

    [%{commands: [command]}] = MixWorkspace.plan(without_preflight(workspace(root)), :compile)
    assert {:ok, _} = DependencyState.observe(root, command, 15_000)
    assert File.exists?(marker)
    File.rm!(marker)

    File.write!(
      path,
      "\nFile.touch!(#{inspect(marker)})\nIO.write(String.duplicate(\"x\", 1024 * 1024 + 1))\n",
      [:append]
    )

    assert :unknown = DependencyState.observe(root, command, 15_000)
    assert File.exists?(marker)
  end

  @tag :private_dir
  test "opaque writers fence other project validations and do not overlap each other", %{
    tmp_dir: root
  } do
    project!(root, "demo")
    project!(Path.join(root, "apps/child"), "child")

    config = [
      root: root,
      projects: [".", "apps/*"],
      tasks: [
        compile: [args: ["compile"], read_only?: true],
        mutate: [args: ["custom.writer"]],
        test: [args: ["test"], read_only?: true]
      ]
    ]

    mapper = fn command ->
      label = hd(command.args) <> "_" <> command.id
      fixture = Gate.command(command.id, label)
      %{command | command: fixture.command, args: fixture.args}
    end

    Gate.with_gate(fn gate ->
      task =
        Gate.run(gate, fn ->
          Impact.run_many!(
            config,
            [
              {:compile, [], [only_projects: ["."]]},
              {:mutate, []},
              {:test, [], [only_projects: ["apps/child"]]}
            ],
            command_mapper: mapper,
            runner: [budget: [cpu: 2]]
          )
        end)

      # Different ids deliberately exercise the global writer boundary,
      # not merely the ordinary per-project predecessor relation.
      for {label, id} <- [
            {"compile_.", "."},
            {"custom.writer_.", "."},
            {"custom.writer_apps/child", "apps/child"},
            {"test_apps/child", "apps/child"}
          ] do
        {^label, ready} = Gate.start(gate, [label])
        Gate.release(ready)
        Gate.completion(gate, id)
      end

      assert [%{selected: 1}, %{selected: 2}, %{selected: 1}] = Gate.await(task)
    end)
  end

  @tag :private_dir
  test "a previous writer can introduce an alias without stale pipeline classification", %{
    tmp_dir: root
  } do
    project!(root, "demo")

    replacement = """
    defmodule Demo.MixProject do
      use Mix.Project
      def project do
        [app: :demo, version: "0.1.0", deps: [], aliases: [compile: &write/1]]
      end
      defp write(_), do: File.write!(".blitz/alias-ran", "yes")
    end
    """

    config = [
      root: root,
      projects: ["."],
      tasks: [
        mutate: [args: ["custom.writer"]],
        compile: [args: ["compile"]]
      ]
    ]

    mapper = fn command ->
      if command.args == ["custom.writer"] do
        %{
          command
          | command: "sh",
            args: ["-c", ~S|printf '%s' "$1" > mix.exs|, "sh", replacement]
        }
      else
        command
      end
    end

    assert [%{selected: 1}, %{selected: 1}] =
             Impact.run_many!(config, [:mutate, :compile],
               command_mapper: mapper,
               runner: @runner
             )

    assert File.read!(Path.join(root, ".blitz/alias-ran")) == "yes"
    assert %{selected: 1, skipped: 0} = Impact.run!(config, :compile, [], runner: @runner)
  end

  @tag :private_dir
  test "a dynamically discovered writer is retried exclusively rather than failed", %{
    tmp_dir: root
  } do
    project!(root, "demo")

    File.write!(Path.join(root, "mix.exs"), """
    defmodule Demo.MixProject do
      use Mix.Project
      def project do
        [app: :demo, version: "0.1.0", deps: [], aliases: dynamic_aliases()]
      end
      defp dynamic_aliases do
        if Mix.env() == :dev, do: [compile: &write/1], else: []
      end
      defp write(_) do
        File.write!(".blitz/writer-count", "run\\n", [:append])
      end
    end
    """)

    config = [
      root: root,
      projects: ["."],
      tasks: [compile: [args: ["compile"], mix_env: :dev, preflight?: false]]
    ]

    assert %{selected: 1, skipped: 0} = Impact.run!(config, :compile, [], runner: @runner)
    assert File.read!(Path.join(root, ".blitz/writer-count")) == "run\n"
    assert %{selected: 1, skipped: 0} = Impact.run!(config, :compile, [], runner: @runner)
    assert File.read!(Path.join(root, ".blitz/writer-count")) == "run\nrun\n"
  end

  @tag :private_dir
  test "an isolated Mix inspector receives EOF even with live parent stdin", %{tmp_dir: root} do
    project!(root, "demo")

    File.write!(
      Path.join(root, "mix.exs"),
      "\nif IO.gets(\"\") != :eof, do: raise(\"unexpected stdin\")\n",
      [:append]
    )

    Blitz.TestSupport.IsolatedVM.run!(
      ~S"""
      command = Blitz.command(id: "inspect", command: "mix", cd: root, env: [{"MIX_ENV", "dev"}])
      assert {:ok, _} = Blitz.MixWorkspace.DependencyState.observe(root, command, 5_000)
      """,
      root: root
    )
  end
end
