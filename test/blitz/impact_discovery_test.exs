defmodule Blitz.ImpactDiscoveryTest do
  use ExUnit.Case, async: true

  setup context do
    Blitz.TestSupport.Fixture.setup_dir(context)
  end

  import Blitz.TestSupport.ImpactFixture

  alias Blitz.MixWorkspace
  alias Blitz.MixWorkspace.DependencyState
  alias Blitz.MixWorkspace.Impact

  @runner [announce?: false, emit_output?: false, budget: [cpu: 1]]

  @tag :private_dir
  test "transitive path inputs are discovered without a consumer graph", %{tmp_dir: root} do
    project!(root, "demo", ~s([{:middle, path: "apps/middle"}]))
    project!(Path.join(root, "apps/middle"), "middle", ~s([{:leaf, path: "../leaf"}]))
    project!(Path.join(root, "apps/leaf"), "leaf")
    workspace = workspace(root)
    opts = options("true")

    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
    assert %{selected: 0, skipped: 1} = Impact.run!(workspace, :compile, [], opts)
    File.write!(Path.join(root, "apps/leaf/lib/leaf.ex"), "# changed\n", [:append])
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :private_dir
  test "shared package requirements across path dependencies are resolved against the root lock",
       %{tmp_dir: root} do
    project!(root, "demo", ~s([{:left, path: "apps/left"}, {:right, path: "apps/right"}]))

    for name <- ["left", "right"] do
      project!(Path.join(root, "apps/#{name}"), name, ~s([{:shared, "~> 1.0"}]))
    end

    File.write!(
      Path.join(root, "mix.lock"),
      ~S|%{shared: {:hex, :shared, "1.0.0", "a", [], [], "hexpm", "b"}}|
    )

    config = without_preflight(workspace(root))
    assert [%{decisions: [missing]}] = Impact.plan(config, :compile, [], runner: @runner).stages
    refute missing.materialized?
    File.mkdir_p!(Path.join(root, "deps/shared"))
    File.write!(Path.join(root, "deps/shared/package.ex"), "# materialized\n")
    assert [%{decisions: [ready]}] = Impact.plan(config, :compile, [], runner: @runner).stages
    assert ready.materialized?
    assert Map.has_key?(ready.graph, "apps/left")
    assert Map.has_key?(ready.graph, "apps/right")
  end

  @tag :private_dir
  test "ordinary preflight detects a missing transitive locked dependency", %{tmp_dir: root} do
    project!(root, "demo", ~s([{:direct, "~> 1.0"}]))

    File.write!(
      Path.join(root, "mix.lock"),
      ~S|%{direct: {:hex, :direct, "1.0.0", "a", [], [{:child, "~> 1.0", [optional: false]}], "hexpm", "b"}, child: {:hex, :child, "1.0.0", "c", [], [], "hexpm", "d"}}|
    )

    File.mkdir_p!(Path.join(root, "deps/direct"))
    File.write!(Path.join(root, "deps/direct/package.ex"), "# materialized\n")
    assert [%{task: :deps_get}, %{task: :compile}] = MixWorkspace.plan(workspace(root), :compile)
    File.mkdir_p!(Path.join(root, "deps/child"))
    File.write!(Path.join(root, "deps/child/package.ex"), "# materialized\n")
    assert [%{task: :compile}] = MixWorkspace.plan(workspace(root), :compile)
  end

  @tag :private_dir
  test "ordinary data-only Mix helpers need no inspector even with an expired budget", %{
    tmp_dir: root
  } do
    project!(root, "demo")

    File.write!(Path.join(root, "mix.exs"), """
    defmodule Demo.MixProject do
      use Mix.Project
      @version "0.1.0"
      def project do
        [app: :demo, version: @version, start_permanent: Mix.env() == :prod,
         deps: deps(), aliases: aliases(), package: package()]
      end
      def application, do: [extra_applications: [:logger]]
      defp deps, do: [{:dependency, "~> 1.0", only: :test}]
      defp aliases, do: [check: ["test"]]
      defp package, do: %{links: %{}}
    end
    """)

    command =
      Blitz.command(id: ".", command: "mix", args: ["test"], cd: root, env: [{"MIX_ENV", "test"}])

    expired = System.monotonic_time(:millisecond) - 1
    assert {:ok, observation} = DependencyState.observe_until(root, command, expired)
    assert observation.aliases == ["check"]
    assert [%{app: "dependency"}] = observation.declarations
  end

  @tag :private_dir
  test "dynamic preflight uses actual custom paths and active transitive locked dependencies", %{
    tmp_dir: root
  } do
    project!(root, "demo")
    marker = Path.join(root, ".blitz/inspected")
    File.mkdir_p!(Path.dirname(marker))

    File.write!(Path.join(root, "mix.exs"), """
    defmodule Demo.MixProject do
      use Mix.Project
      def project do
        File.touch!(#{inspect(marker)})
        [app: :demo, version: "0.1.0", deps_path: System.fetch_env!("FIXTURE_DEPS_PATH"),
         lockfile: "custom.lock", deps: deps()]
      end
      defp deps do
        if Mix.env() == :test, do: [{:direct, "~> 1.0"}], else: []
      end
    end
    """)

    File.write!(
      Path.join(root, "custom.lock"),
      ~S|%{direct: {:hex, :direct, "1.0.0", "a", [], [{:child, "~> 1.0", [optional: false]}], "hexpm", "b"}, child: {:hex, :child, "1.0.0", "c", [], [], "hexpm", "d"}}|
    )

    File.mkdir_p!(Path.join(root, "vendor/direct"))
    File.write!(Path.join(root, "vendor/direct/package.ex"), "# materialized\n")

    config = [
      root: root,
      projects: ["."],
      isolation: [deps_path: false],
      tasks: [
        test: [
          args: ["test"],
          mix_env: :test,
          env: fn _ -> [{"FIXTURE_DEPS_PATH", "vendor"}, {"MIX_DEPS_PATH", nil}] end
        ]
      ]
    ]

    assert [%{task: :test}] = MixWorkspace.plan(config, :test)
    refute File.exists?(marker)

    inspected =
      Keyword.update!(config, :tasks, fn tasks ->
        Keyword.update!(tasks, :test, &Keyword.put(&1, :preflight?, :inspect))
      end)

    assert [%{task: :deps_get, commands: [acquire]}, %{task: :test}] =
             MixWorkspace.plan(inspected, :test)

    assert File.exists?(marker)
    assert Map.new(acquire.env)["FIXTURE_DEPS_PATH"] == "vendor"
    assert Map.new(acquire.env)["MIX_ENV"] == "test"

    assert [%{task: :deps_get}, %{task: :test}] =
             Impact.plan(config, :test, [], runner: @runner).stages

    File.mkdir_p!(Path.join(root, "vendor/child"))
    File.write!(Path.join(root, "vendor/child/package.ex"), "# materialized\n")
    assert [%{task: :test}] = MixWorkspace.plan(inspected, :test)
  end

  @tag :private_dir
  test "all selected projects share one initial discovery budget", %{tmp_dir: root} do
    for app <- ["first", "second", "third"] do
      project_root = Path.join(root, app)
      project!(project_root, app)
      marker = Path.join(project_root, "inspected")

      File.write!(
        Path.join(project_root, "mix.exs"),
        """
        File.touch!(#{inspect(marker)})
        receive do
          :continue -> :ok
        end
        """,
        [:append]
      )
    end

    config =
      MixWorkspace.load!(
        root: root,
        projects: ["first", "second", "third"],
        tasks: [compile: [args: ["compile"]]]
      )

    deadline = DependencyState.deadline(5_000)

    assert [%{task: :compile, commands: commands}] =
             MixWorkspace.plan_until(
               config,
               :compile,
               [],
               deadline,
               MixWorkspace.project_paths(config),
               inspect?: true
             )

    assert Enum.map(commands, & &1.id) == ["first", "second", "third"]
    assert File.exists?(Path.join(root, "first/inspected"))
    refute File.exists?(Path.join(root, "second/inspected"))
    refute File.exists?(Path.join(root, "third/inspected"))
  end

  @tag :private_dir
  test "ordinary planning keeps fixed-path bootstrap without evaluating dynamic dependency helpers",
       %{tmp_dir: root} do
    project!(root, "demo")
    marker = Path.join(root, "inspected")

    File.write!(Path.join(root, "mix.exs"), """
    defmodule Demo.MixProject do
      use Mix.Project
      def project do
        [app: :demo, version: "0.1.0", deps: deps()]
      end
      defp deps do
        File.touch!(#{inspect(marker)})
        []
      end
    end
    """)

    File.write!(Path.join(root, "mix.lock"), "%{}")
    assert [%{task: :deps_get}, %{task: :compile}] = MixWorkspace.plan(workspace(root), :compile)
    refute File.exists?(marker)
    File.mkdir_p!(Path.join(root, "deps"))
    assert [%{task: :compile}] = MixWorkspace.plan(workspace(root), :compile)
    refute File.exists?(marker)
  end

  @tag :private_dir
  test "preflight shares the mapped target environment and scheduling identity", %{tmp_dir: root} do
    project!(root, "demo", ~s([{:missing, "~> 1.0", only: :test}]))
    config = workspace(root)

    mapper = fn command ->
      %{
        command
        | env:
            Blitz.Command.normalize_env([
              {"MIX_ENV", "test"} | List.keydelete(command.env, "MIX_ENV", 0)
            ])
      }
    end

    assert [%{task: :deps_get, commands: [acquire]}, %{task: :compile}] =
             Impact.plan(config, :compile, [], command_mapper: mapper, runner: @runner).stages

    assert Map.new(acquire.env)["MIX_ENV"] == "test"

    renamed = fn command -> %{mapper.(command) | id: "renamed"} end

    assert [%{commands: [%{id: "renamed"}]}, %{commands: [%{id: "renamed"}]}] =
             Impact.plan(config, :compile, [], command_mapper: renamed, runner: @runner).stages
  end

  @tag :private_dir
  test "automatic acquisition maps original contexts once and precedes renamed validation", %{
    tmp_dir: root
  } do
    project!(root, "outer")
    child = Path.join(root, "subdir")
    project!(child, "inner", ~s([{:missing, "~> 1.0"}]))

    File.write!(
      Path.join(child, "mix.lock"),
      ~S|%{missing: {:hex, :missing, "1.0.0", "a", [], [], "hexpm", "b"}}|
    )

    config = [
      root: root,
      projects: ["."],
      isolation: [deps_path: false],
      tasks: [
        deps_get: [
          args: ["deps.get"],
          read_only?: true,
          env: fn _ -> [{"ACQUIRE_ONLY", "yes"}] end
        ],
        compile: [args: ["compile"], read_only?: true]
      ]
    ]

    parent = self()

    mapper = fn command ->
      task = hd(command.args)
      send(parent, {:mapped_context, task, command.id, command.cd})
      context = Map.new(command.env)

      env =
        context |> Map.put("MIX_ENV", "test") |> Map.update("MAPPED", "once", &(&1 <> "-again"))

      script =
        case task do
          "deps.get" ->
            "test \"$ACQUIRE_ONLY\" = yes && test \"$MAPPED\" = once && mkdir -p deps/missing"

          "compile" ->
            "test \"$MAPPED\" = once && test -d deps/missing && mkdir -p .blitz && echo run >> .blitz/compiled"
        end

      %{
        command
        | id: "renamed",
          cd: Path.join(command.cd, "subdir"),
          command: "sh",
          args: ["-c", script],
          env: Map.to_list(env)
      }
    end

    opts = [command_mapper: mapper, runner: @runner]

    assert [%{task: :deps_get, commands: [acquire]}, %{task: :compile, commands: [target]}] =
             Impact.plan(config, :compile, [], opts).stages

    assert acquire.id == target.id and target.id == "renamed"
    assert acquire.cd == target.cd and target.cd == child
    assert Map.new(acquire.env)["MAPPED"] == "once"
    assert Map.new(acquire.env)["ACQUIRE_ONLY"] == "yes"
    assert_received {:mapped_context, "compile", ".", ^root}
    assert_received {:mapped_context, "deps.get", ".", ^root}
    refute_received {:mapped_context, _, _, _}

    assert %{selected: 2, executed_results: [acquired, validated]} =
             Impact.run!(config, :compile, [], opts)

    assert acquired.project_path == "renamed"
    assert validated.project_path == "renamed"
    assert validated.status == "passed"
    assert File.read!(Path.join(child, ".blitz/compiled")) == "run\n"
    assert %{selected: 0, skipped: 1} = Impact.run!(config, :compile, [], opts)
    assert File.read!(Path.join(child, ".blitz/compiled")) == "run\n"
  end

  @tag :private_dir
  test "duplicate mapped ids are rejected before any command is launched", %{tmp_dir: root} do
    project!(root, "demo")
    project!(Path.join(root, "apps/other"), "other")
    config = [root: root, projects: [".", "apps/*"], tasks: [compile: [args: ["compile"]]]]

    assert_raise ArgumentError, ~r/duplicate mapped command id/, fn ->
      Impact.plan(config, :compile, [], command_mapper: &%{&1 | id: "same"})
    end
  end

  @tag :private_dir
  test "state directory cannot contain a mapped project outside the workspace", %{tmp_dir: root} do
    workspace_root = Path.join(root, "workspace")
    store_root = Path.join(root, "state")
    mapped_root = Path.join(store_root, "mapped")
    project!(workspace_root, "demo")
    project!(mapped_root, "mapped")
    config = without_preflight(workspace(workspace_root))
    mapper = fn command -> %{command | id: "renamed", cd: mapped_root} end

    assert_raise ArgumentError, ~r/state directory cannot contain/, fn ->
      Impact.plan(config, :compile, [], store_dir: store_root, command_mapper: mapper)
    end
  end

  @tag :private_dir
  test "ordinary bootstrap resolves data-only lock and deps paths without running dynamic helpers",
       %{tmp_dir: root} do
    project!(root, "demo")
    marker = Path.join(root, "evaluated")

    File.write!(Path.join(root, "mix.exs"), """
    defmodule Demo.MixProject do
      use Mix.Project
      @lockfile "custom.lock"
      def project, do: [app: :demo, version: "0.1.0", lockfile: @lockfile, deps_path: vendor(), deps: deps()]
      defp vendor, do: "vendor"
      defp deps do
        File.touch!(#{inspect(marker)})
        []
      end
    end
    """)

    File.write!(Path.join(root, "custom.lock"), "%{}")
    config = Keyword.put(workspace(root), :isolation, deps_path: false)
    assert [%{task: :deps_get}, %{task: :compile}] = MixWorkspace.plan(config, :compile)
    refute File.exists?(marker)
    File.mkdir_p!(Path.join(root, "vendor"))
    assert [%{task: :compile}] = MixWorkspace.plan(config, :compile)
    refute File.exists?(marker)
  end

  @tag :private_dir
  test "unselected dynamic projects are not inspected during planning", %{tmp_dir: root} do
    project!(root, "demo")
    child = Path.join(root, "apps/child")
    project!(child, "child")
    marker = Path.join(child, "inspected")
    File.write!(Path.join(child, "mix.exs"), "\nFile.touch!(#{inspect(marker)})\n", [:append])
    config = [root: root, projects: [".", "apps/*"], tasks: [compile: [args: ["compile"]]]]

    assert [%{decisions: [%{command: %{id: "."}}]}] =
             Impact.plan(config, :compile, [], only_projects: ["."], runner: @runner).stages

    refute File.exists?(marker)
  end

  @tag :private_dir
  test "dynamic project discovery does not evaluate project code in the coordinator", %{
    tmp_dir: root
  } do
    key = {__MODULE__, :isolated_discovery, root}
    on_exit(fn -> :persistent_term.erase(key) end)
    project!(root, "demo")
    path = Path.join(root, "mix.exs")
    File.write!(path, File.read!(path) <> "\n:persistent_term.put(#{inspect(key)}, true)\n")
    [%{commands: [command]}] = MixWorkspace.plan(workspace(root), :compile)
    assert {:ok, %{declarations: []}} = DependencyState.observe(root, command)
    refute :persistent_term.get(key, false)
  end

  @tag :private_dir
  test "invalid lock expressions are not executed or treated as empty dependency lists", %{
    tmp_dir: root
  } do
    path = Path.join(root, "mix.lock")
    unexpected = Path.join(root, "unexpected")
    File.write!(path, "File.write!(#{inspect(unexpected)}, \"bad\"); %{}")
    assert :unknown = DependencyState.read_lock(path)
    refute File.exists?(unexpected)
  end

  @tag :private_dir
  test "alternate Mix project selection cannot reuse the default project's evidence", %{
    tmp_dir: root
  } do
    project!(root, "demo")
    alternate = Path.join(root, "alternate.exs")
    File.cp!(Path.join(root, "mix.exs"), alternate)

    config = [
      root: root,
      tasks: [compile: [args: ["compile"], env: fn _ -> [{"MIX_EXS", alternate}] end]]
    ]

    assert %{selected: 1} = Impact.run!(config, :compile, [], runner: @runner)
    File.write!(alternate, "raise \"alternate project changed\"")

    assert_raise Blitz.Error, ~r/alternate project changed/, fn ->
      Impact.run!(config, :compile, [], runner: @runner)
    end
  end

  @tag :private_dir
  test "explicit deps.get discovery uses its selection flags rather than the CLI environment",
       %{tmp_dir: root} do
    project!(root, "demo", ~s([{:package, ">= 0.0.0", only: :test, targets: [:device]}]))

    command =
      Blitz.command(
        id: ".",
        command: "mix",
        args: ["deps.get"],
        cd: root,
        env: [
          {"MIX_ENV", "dev"},
          {"MIX_TARGET", "host"}
        ]
      )

    assert {:ok, %{declarations: [%{app: "package"}]}} = DependencyState.observe(root, command)

    command = %{command | args: ["deps.get", "--only", "dev", "--target", "device"]}
    assert {:ok, %{declarations: []}} = DependencyState.observe(root, command)

    command = %{command | args: ["deps.get", "--only", "test", "--target", "device"]}
    assert {:ok, %{declarations: [%{app: "package"}]}} = DependencyState.observe(root, command)

    command = %{command | args: ["test"], env: [{"MIX_ENV", nil}]}
    assert :unknown = DependencyState.observe(root, command)
  end

  @tag :private_dir
  test "umbrella roots stay unverified and sibling dependencies use paths", %{tmp_dir: root} do
    project!(Path.join(root, "apps/sibling"), "sibling")
    project!(Path.join(root, "apps/consumer"), "consumer", ~s([{:sibling, in_umbrella: true}]))

    File.write!(Path.join(root, "mix.exs"), """
    defmodule Umbrella.MixProject do
      use Mix.Project
      def project, do: [apps_path: "apps"]
    end
    """)

    [%{commands: [command]}] = MixWorkspace.plan(without_preflight(workspace(root)), :compile)
    assert :unknown = DependencyState.observe(root, command)

    consumer = Path.join(root, "apps/consumer")
    sibling = Path.join(root, "apps/sibling")
    command = %{command | cd: consumer, env: [{"MIX_ENV", "test"}]}

    assert {:ok, %{declarations: [%{app: "sibling", path: ^sibling, env: "test"}]}} =
             DependencyState.observe(consumer, command)
  end

  @tag :private_dir
  test "locked Git closure requires the reachable child and the pinned checkout", %{tmp_dir: root} do
    project = Path.join(root, "workspace")
    parent = Path.join(root, "parent")
    leaf = Path.join(root, "leaf")
    project!(leaf, "leaf")
    project!(parent, "parent", "[{:leaf, git: #{inspect(leaf)}}]")
    project!(project, "demo", "[{:parent, git: #{inspect(parent)}}]")

    revisions =
      for path <- [parent, leaf] do
        git!(path, ["init"])
        git!(path, ["add", "."])

        git!(path, [
          "-c",
          "user.name=Blitz",
          "-c",
          "user.email=blitz@example.test",
          "commit",
          "-m",
          "fixture"
        ])

        git!(path, ["rev-parse", "HEAD"]) |> String.trim()
      end

    [parent_rev, leaf_rev] = revisions
    lock = %{parent: {:git, parent, parent_rev, []}, leaf: {:git, leaf, leaf_rev, []}}
    File.write!(Path.join(project, "mix.lock"), inspect(lock))
    checkout = Path.join(project, "deps/parent")
    File.mkdir_p!(Path.dirname(checkout))
    git!(project, ["clone", "--quiet", parent, checkout])
    config = workspace(project)

    assert [%{task: :deps_get}, %{task: :compile}] = MixWorkspace.plan(config, :compile)
    git!(project, ["clone", "--quiet", leaf, Path.join(project, "deps/leaf")])
    assert [%{task: :compile}] = MixWorkspace.plan(config, :compile)

    assert [%{decisions: [ready]}] = Impact.plan(config, :compile, [], runner: @runner).stages
    assert ready.materialized?

    File.rm!(Path.join(checkout, "lib/parent.ex"))

    assert [%{decisions: [incomplete]}] =
             Impact.plan(config, :compile, [], runner: @runner).stages

    refute incomplete.materialized?
    git!(checkout, ["restore", "lib/parent.ex"])

    git!(checkout, [
      "-c",
      "user.name=Blitz",
      "-c",
      "user.email=blitz@example.test",
      "commit",
      "--allow-empty",
      "-m",
      "wrong pin"
    ])

    assert [%{task: :deps_get}, %{task: :compile}] = MixWorkspace.plan(config, :compile)
  end

  @tag :private_dir
  test "custom source and test directories affect actual native validation", %{tmp_dir: root} do
    project!(root, "demo")
    File.mkdir_p!(Path.join(root, "custom_src"))
    File.mkdir_p!(Path.join(root, "custom_tests"))
    File.mkdir_p!(Path.join(root, "custom_config"))

    File.write!(Path.join(root, "mix.exs"), ~S"""
    defmodule Demo.MixProject do
      use Mix.Project
      def project do
        [app: :demo, version: "0.1.0", elixirc_paths: ["custom_src"],
         test_paths: ["custom_tests"], config_path: "custom_config/config.exs"]
      end
    end
    """)

    source = Path.join(root, "custom_src/demo.ex")
    test_file = Path.join(root, "custom_tests/demo_test.exs")
    File.write!(source, "defmodule Demo do\n  def answer, do: 42\nend\n")
    File.write!(Path.join(root, "custom_tests/test_helper.exs"), "ExUnit.start()\n")
    config_file = Path.join(root, "custom_config/config.exs")
    File.write!(config_file, "import Config\nimport_config \"settings.exs\"\n")
    settings = Path.join(root, "custom_config/settings.exs")
    File.write!(settings, "import Config\nconfig :demo, configured: 1\n")

    File.write!(test_file, ~S"""
    defmodule DemoTest do
      use ExUnit.Case, async: true
      test "answer" do
        assert Demo.answer() == 42
        assert Application.fetch_env!(:demo, :configured) == 1
      end
    end
    """)

    git!(root, ["init"])

    File.write!(
      Path.join(root, ".gitignore"),
      "custom_src/\ncustom_tests/\ncustom_config/\n_build/\n.blitz/\n"
    )

    git!(root, ["add", "."])

    git!(root, [
      "-c",
      "user.name=Blitz",
      "-c",
      "user.email=blitz@example.test",
      "commit",
      "-m",
      "fixture"
    ])

    config = [
      root: root,
      projects: ["."],
      tasks: [
        compile: [args: ["compile", "--force"], mix_env: :test],
        test: [args: ["test"], mix_env: :test]
      ]
    ]

    opts = [
      runner: @runner,
      command_mapper: fn command ->
        %{
          command
          | env:
              List.keystore(
                command.env,
                "ELIXIR_ERL_OPTIONS",
                0,
                {"ELIXIR_ERL_OPTIONS", "+S 2:2 +SDcpu 1 +SDio 1"}
              )
        }
      end
    ]

    assert %{selected: 1} = Impact.run!(config, :compile, [], opts)
    assert %{skipped: 1} = Impact.run!(config, :compile, [], opts)
    assert %{selected: 1} = Impact.run!(config, :test, [], opts)
    assert %{skipped: 1} = Impact.run!(config, :test, [], opts)
    File.write!(source, "defmodule Demo do\n  def answer, do: 41\nend\n")
    assert %{selected: 1} = Impact.run!(config, :compile, [], opts)
    assert_raise Blitz.Error, fn -> Impact.run!(config, :test, [], opts) end
    File.write!(test_file, String.replace(File.read!(test_file), "== 42", "== 41"))
    assert %{selected: 1} = Impact.run!(config, :test, [], opts)
    assert %{skipped: 1} = Impact.run!(config, :test, [], opts)
    File.write!(settings, "import Config\nconfig :demo, configured: 2\n")
    assert_raise Blitz.Error, fn -> Impact.run!(config, :test, [], opts) end
  end
end
