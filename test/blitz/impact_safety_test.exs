defmodule Blitz.ImpactSafetyTest do
  use ExUnit.Case, async: true

  alias Blitz.MixWorkspace
  alias Blitz.MixWorkspace.{DependencyState, Impact, ProjectState}
  alias Blitz.TestState.{Hash, Store}
  alias Blitz.TestSupport.CommandGate, as: Gate
  alias Blitz.TestSupport.IsolatedVM

  @runner [announce?: false, emit_output?: false, budget: [cpu: 1]]

  @tag :tmp_dir
  test "automatic historical evidence survives A to B to A", %{tmp_dir: root} do
    project!(root, "demo")
    source = Path.join(root, "lib/demo.ex")
    original = File.read!(source)
    workspace = workspace(root)
    opts = options("true")

    assert %{selected: 1, skipped: 0, executed_results: [record]} =
             Impact.run!(workspace, :compile, [], opts)

    assert record.project_path == "."
    assert record.task == "compile"
    assert record.status == "passed"
    assert is_binary(record.result_id)
    assert is_binary(record.task_state_hash)

    assert %{selected: 0, skipped: 1, executed_results: []} =
             Impact.run!(workspace, :compile, [], opts)

    File.write!(source, original <> "\n# changed\n")
    assert %{selected: 1, skipped: 0} = Impact.run!(workspace, :compile, [], opts)
    File.write!(source, original)
    assert %{selected: 0, skipped: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :tmp_dir
  test "a forced failed attempt revokes the exact pass and the clean manifest", %{tmp_dir: root} do
    project!(root, "demo")
    git!(root, ["init"])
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

    workspace = workspace(root)
    opts = options("test ! -f .blitz/fail")

    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
    assert %{selected: 0, fast_skipped?: true} = Impact.run!(workspace, :compile, [], opts)
    File.touch!(Path.join(root, ".blitz/fail"))

    assert_raise Blitz.Error, fn ->
      Impact.run!(workspace, :compile, [], Keyword.put(opts, :force, true))
    end

    File.rm!(Path.join(root, ".blitz/fail"))
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :tmp_dir
  test "a successful command with changing inputs cannot publish its prior or final state", %{
    tmp_dir: root
  } do
    project!(root, "demo")
    workspace = workspace(root)
    opts = options("printf '# change\\n' >> lib/demo.ex")
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :tmp_dir
  test "missing declared outputs prevent historical skips", %{tmp_dir: root} do
    project!(root, "demo")

    workspace =
      Keyword.put(workspace(root), :tasks,
        compile: [args: ["compile"], read_only?: true, required_outputs: ["_build/proof"]]
      )

    opts = options("mkdir -p _build; touch _build/proof")

    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
    assert %{selected: 0, skipped: 1} = Impact.run!(workspace, :compile, [], opts)
    File.rm!(Path.join(root, "_build/proof"))
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :tmp_dir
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

  @tag :tmp_dir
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
    assert [%{decisions: [ready]}] = Impact.plan(config, :compile, [], runner: @runner).stages
    assert ready.materialized?
    assert Map.has_key?(ready.graph, "apps/left")
    assert Map.has_key?(ready.graph, "apps/right")
  end

  @tag :tmp_dir
  test "ordinary preflight detects a missing transitive locked dependency", %{tmp_dir: root} do
    project!(root, "demo", ~s([{:direct, "~> 1.0"}]))

    File.write!(
      Path.join(root, "mix.lock"),
      ~S|%{direct: {:hex, :direct, "1.0.0", "a", [], [{:child, "~> 1.0", [optional: false]}], "hexpm", "b"}, child: {:hex, :child, "1.0.0", "c", [], [], "hexpm", "d"}}|
    )

    File.mkdir_p!(Path.join(root, "deps/direct"))
    assert [%{task: :deps_get}, %{task: :compile}] = MixWorkspace.plan(workspace(root), :compile)
    File.mkdir_p!(Path.join(root, "deps/child"))
    assert [%{task: :compile}] = MixWorkspace.plan(workspace(root), :compile)
  end

  @tag :tmp_dir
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

  @tag :tmp_dir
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
    assert [%{task: :test}] = MixWorkspace.plan(inspected, :test)
  end

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
  test "failed or expired inspection never authorizes automatic acquisition or passing evidence",
       %{tmp_dir: root} do
    project!(root, "demo")
    File.write!(Path.join(root, "mix.exs"), "raise \"cannot discover\"\n", [:append])
    config = workspace(root)
    [%{commands: [command]}] = MixWorkspace.plan(config, :compile)
    expired = System.monotonic_time(:millisecond) - 1
    assert :unknown = DependencyState.acquisition_status(command, expired, true)

    assert :unknown =
             DependencyState.acquisition_status(
               command,
               DependencyState.deadline(:infinity),
               true
             )

    assert [%{task: :compile, decisions: [decision]}] =
             Impact.plan(config, :compile, [], runner: @runner).stages

    assert decision.decision == :run
    refute decision.known?
    refute decision.covered?
  end

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
  test "duplicate mapped ids are rejected before any command is launched", %{tmp_dir: root} do
    project!(root, "demo")
    project!(Path.join(root, "apps/other"), "other")
    config = [root: root, projects: [".", "apps/*"], tasks: [compile: [args: ["compile"]]]]

    assert_raise ArgumentError, ~r/duplicate mapped command id/, fn ->
      Impact.plan(config, :compile, [], command_mapper: &%{&1 | id: "same"})
    end
  end

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
  test "invalid lock expressions are not executed or treated as empty dependency lists", %{
    tmp_dir: root
  } do
    path = Path.join(root, "mix.lock")
    unexpected = Path.join(root, "unexpected")
    File.write!(path, "File.write!(#{inspect(unexpected)}, \"bad\"); %{}")
    assert :unknown = DependencyState.read_lock(path)
    refute File.exists?(unexpected)
  end

  @tag :tmp_dir
  test "state store refuses unrelated files and malformed pass records", %{tmp_dir: root} do
    File.write!(Path.join(root, "unrelated"), "keep")
    assert_raise ArgumentError, fn -> Store.ensure_store!(Store.new(root, store_dir: root)) end
    assert File.read!(Path.join(root, "unrelated")) == "keep"
    store = Store.new(root)
    Store.ensure_store!(store)
    digest = String.duplicate("a", 64)
    File.write!(Path.join([store.root, "states", digest <> ".json"]), ~s({"status":"passed"}))
    refute Store.covered?(store, digest)
  end

  test "only an unambiguous check-formatted invocation is reusable" do
    assert ProjectState.check_formatted?(["--check-formatted"])
    refute ProjectState.check_formatted?([])
    refute ProjectState.check_formatted?(["--", "--check-formatted"])
    refute ProjectState.check_formatted?(["--check-formatted", "--no-check-formatted"])
  end

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
  test "literal and dynamic alias keys classify actual Mix commands without a second VM", %{
    tmp_dir: root
  } do
    project!(root, "demo")
    path = Path.join(root, "mix.exs")

    File.write!(path, """
    defmodule Demo.MixProject do
      use Mix.Project
      @version "0.1.0"
      def project do
        [app: :demo, version: @version, deps: [], aliases: aliases()]
      end
      defp aliases do
        [compile: ["format", "compile"], setup: ["deps.get"]]
      end
    end
    """)

    config =
      Keyword.put(workspace(root), :tasks, compile: [args: ["compile"]], test: [args: ["test"]])

    [%{commands: [command]}] = MixWorkspace.plan(config, :compile)
    assert Enum.sort(DependencyState.literal_aliases(root, command)) == ["compile", "setup"]
    assert {:ok, %{aliases: aliases}} = DependencyState.observe(root, command)
    assert "compile" in aliases

    for task <- [:compile, :test] do
      [%{decisions: [decision]}] = Impact.plan(config, task, [], runner: @runner).stages
      assert decision.semantics == :writer
      assert decision.decision == :run
      refute decision.reusable?
    end
  end

  @tag :tmp_dir
  test "conventional actual Mix commands use their own task profile without declarations", %{
    tmp_dir: root
  } do
    project!(root, "demo")
    config = Keyword.put(workspace(root), :tasks, check: [args: ["test"]])
    [%{decisions: [decision]}] = Impact.plan(config, :check, [], runner: @runner).stages
    assert decision.semantics == {:validation, :test}
    assert decision.reusable?

    # A mapped writer is never made safe by a workspace task's name.
    mapper = fn command -> %{command | command: "sh", args: ["-c", "true"]} end

    [%{decisions: [mapped]}] =
      Impact.plan(config, :check, [], runner: @runner, command_mapper: mapper).stages

    assert mapped.semantics == :writer
    refute mapped.reusable?
  end

  @tag :tmp_dir
  test "an opaque mapped command and a semantic key alone never authorize a skip", %{
    tmp_dir: root
  } do
    project!(root, "demo")

    config =
      Keyword.put(workspace(root), :tasks, compile: [args: ["compile"], evidence: "opaque"])

    opts = options("true")
    assert %{selected: 1, skipped: 0} = Impact.run!(config, :compile, [], opts)
    assert %{selected: 1, skipped: 0} = Impact.run!(config, :compile, [], opts)

    store = Store.new(root)
    [%{decisions: [decision]}] = Impact.plan(config, :compile, [], opts).stages
    refute Store.covered?(store, decision.task_state_hash)
    assert decision.semantics == :writer
  end

  @tag :tmp_dir
  test "an opaque command preserves passing history for different argv", %{tmp_dir: root} do
    project!(root, "demo")
    config = [root: root, tasks: [compile: [args: ["compile"], preflight?: false]]]

    assert %{executed_results: [%{status: "passed"}]} =
             Impact.run!(config, :compile, [], runner: @runner)

    assert %{executed_results: [%{status: "unverified"}]} =
             Impact.run!(config, :compile, [], options("true"))

    assert %{selected: 0, skipped: 1} = Impact.run!(config, :compile, [], runner: @runner)
  end

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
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

  @tag :tmp_dir
  test "cold, warm and immediate dirty observations do not repeat inspection unnecessarily", %{
    tmp_dir: root
  } do
    project!(root, "demo")
    log = Path.join(root, ".blitz/inspections")
    File.mkdir_p!(Path.dirname(log))

    File.write!(
      Path.join(root, "mix.exs"),
      "\nFile.write!(#{inspect(log)}, \"observed\\n\", [:append])\n",
      [:append]
    )

    config = without_preflight(workspace(root))
    opts = options("true")

    assert %{selected: 1} = Impact.run!(config, :compile, [], opts)
    assert File.read!(log) == "observed\nobserved\n"
    File.write!(log, "")
    assert %{skipped: 1} = Impact.run!(config, :compile, [], opts)
    assert File.read!(log) == "observed\n"
    File.write!(log, "")
    File.write!(Path.join(root, "lib/demo.ex"), "# dirty\n", [:append])
    assert %{selected: 1} = Impact.run!(config, :compile, [], opts)
    assert File.read!(log) == "observed\nobserved\n"
  end

  @tag :tmp_dir
  test "environment scope is conservative by default and opt-in for inherited variables", %{
    tmp_dir: root
  } do
    project!(root, "demo")
    defaults = Keyword.put(workspace(root), :tasks, compile: [args: ["compile"]])

    IsolatedVM.run!(
      ~S"""
      alias Blitz.MixWorkspace.Impact
      System.put_env("CI_TEST_NONCE", "one")
      System.put_env("CI_TEST_MODE", "test")
      scoped = Keyword.put(defaults, :tasks, [compile: [args: ["compile"], env_inputs: ["CI_TEST_MODE"]]])
      digest = fn config ->
        [%{decisions: [decision]}] = Impact.plan(config, :compile, [], runner: runner).stages
        decision.task_state_hash
      end
      full = digest.(defaults)
      narrow = digest.(scoped)
      System.put_env("CI_TEST_NONCE", "two")
      refute digest.(defaults) == full
      assert digest.(scoped) == narrow
      System.put_env("CI_TEST_MODE", "other")
      refute digest.(scoped) == narrow
      override = fn value -> Keyword.put(scoped, :tasks, [compile: [args: ["compile"],
        env_inputs: [], env: fn _ -> [{"CI_TEST_NONCE", value}] end]]) end
      refute digest.(override.("one")) == digest.(override.("two"))
      """,
      defaults: defaults,
      runner: @runner
    )
  end

  @tag :tmp_dir
  test "workspace environment exclusions retain protected and explicit child inputs", %{
    tmp_dir: root
  } do
    project!(root, "demo")

    config =
      Keyword.put(
        workspace(root),
        :env_inputs,
        {:except, ["CI_FIXTURE_NONCE", "MIX_FIXTURE_MODE"]}
      )

    IsolatedVM.run!(
      ~S"""
      alias Blitz.MixWorkspace.Impact
      Enum.each(["CI_FIXTURE_NONCE", "CI_FIXTURE_MODE", "MIX_FIXTURE_MODE"], &System.put_env(&1, "one"))
      digest = fn config ->
        [%{decisions: [decision]}] = Impact.plan(config, :compile, [], runner: runner).stages
        decision.task_state_hash
      end
      initial = digest.(config)
      System.put_env("CI_FIXTURE_NONCE", "two")
      assert digest.(config) == initial
      System.put_env("CI_FIXTURE_MODE", "two")
      refute digest.(config) == initial
      System.put_env("CI_FIXTURE_MODE", "one")
      System.put_env("MIX_FIXTURE_MODE", "two")
      refute digest.(config) == initial
      overrides = fn value -> Keyword.put(config, :tasks, [compile: [args: ["compile"],
        env: fn _ -> [{"CI_FIXTURE_NONCE", value}] end]]) end
      refute digest.(overrides.("a")) == digest.(overrides.("b"))
      """,
      config: config,
      runner: @runner
    )
  end

  @tag :tmp_dir
  test "mutating Impact invocations automatically bound historical passes", %{tmp_dir: root} do
    project!(root, "demo")
    source = Path.join(root, "lib/demo.ex")
    config = workspace(root)
    opts = Keyword.put(options("true"), :keep_per_task, 2)
    store = Store.new(root)

    for {state, timestamp} <- Enum.with_index(["# A", "# B", "# C"], 1) do
      File.write!(source, state)
      assert %{selected: 1, executed_results: [record]} = Impact.run!(config, :compile, [], opts)
      # Keep the order independent of wall-clock adjustments or timestamp ties.
      path = Path.join([store.root, "states", record.task_state_hash <> ".json"])
      saved = File.read!(path) |> JSON.decode!() |> Map.put("recorded_at_us", timestamp)
      File.write!(path, JSON.encode!(saved))
    end

    assert length(Path.wildcard(Path.join(store.root, "states/*.json"))) == 2
    File.write!(source, "# B")
    assert %{selected: 0, skipped: 1} = Impact.run!(config, :compile, [], opts)
    File.write!(source, "# A")
    assert %{selected: 1} = Impact.run!(config, :compile, [], opts)
    assert length(Path.wildcard(Path.join(store.root, "states/*.json"))) == 2

    assert_raise Blitz.Error, fn ->
      Impact.run!(config, :compile, [], Keyword.merge(opts, options("exit 7")))
    end

    assert length(Path.wildcard(Path.join(store.root, "states/*.json"))) <= 2
  end

  @tag :tmp_dir
  test "pruning bounds history and cannot leave a resurrectable manifest or baseline", %{
    tmp_dir: root
  } do
    store = Store.new(root, retention: :audit)

    hashes =
      for n <- 1..3 do
        digest = Hash.hash("state", n)

        Store.append_result!(store, %{
          task_state_hash: digest,
          project_path: ".",
          task: "test",
          status: "passed"
        })

        # Explicit fixture timestamps make retention order deterministic.
        path = Path.join([store.root, "states", digest <> ".json"])
        record = File.read!(path) |> JSON.decode!() |> Map.put("recorded_at_us", n)
        File.write!(path, JSON.encode!(record))
        digest
      end

    [old, middle, newest] = hashes
    other = Hash.hash("other", 1)

    Store.append_result!(store, %{
      task_state_hash: other,
      project_path: "other",
      task: "test",
      status: "passed"
    })

    for {digest, n} <- Enum.with_index(hashes, 1) do
      manifest = Hash.hash("pipeline", n)

      Store.write_pipeline_manifest!(store, %{
        pipeline_hash: manifest,
        status: "passed",
        task_state_hashes: [digest],
        total_commands: 1
      })

      path = Path.join([store.root, "manifests", manifest <> ".json"])
      record = File.read!(path) |> JSON.decode!() |> Map.put("recorded_at_us", n)
      File.write!(path, JSON.encode!(record))
    end

    workspace = Hash.hash("workspace", 1)

    Store.write_clean_baseline!(store, %{
      workspace_state_hash: workspace,
      entries: Enum.map(hashes, &%{project_path: ".", task: "test", task_state_hash: &1})
    })

    Store.with_lock(store, fn _fresh_index? ->
      Store.prune!(store, keep_per_task: 2, keep_manifests: 1)
    end)

    refute Store.covered?(store, old)
    assert Enum.all?([middle, newest, other], &Store.covered?(store, &1))
    assert length(Path.wildcard(Path.join(store.root, "manifests/*.json"))) == 1
    assert {:ok, entries} = Store.latest_clean_baseline(store, workspace)
    refute Store.covered_by_baseline?(entries, ".", :test, old)
    assert File.exists?(Path.join(store.root, "results.ndjson"))

    assert_raise ArgumentError, fn ->
      Store.with_lock(store, fn _fresh_index? -> Store.prune!(store, keep_per_task: -1) end)
    end
  end

  @tag :tmp_dir
  test "default compact prune preserves valid history beyond the former limits", %{tmp_dir: root} do
    store = Store.new(root)

    for n <- 1..35 do
      digest = Hash.hash("state", n)

      Store.append_result!(store, %{
        task_state_hash: digest,
        project_path: ".",
        task: "test",
        status: "passed"
      })
    end

    keep = Hash.hash("state", 36)

    Store.append_result!(store, %{
      task_state_hash: keep,
      project_path: "other",
      task: "test",
      status: "passed"
    })

    for n <- 1..65 do
      Store.write_pipeline_manifest!(store, %{
        pipeline_hash: Hash.hash("pipeline", n),
        status: "passed",
        total_commands: 1,
        task_state_hashes: [keep]
      })
    end

    Store.with_lock(store, fn _fresh_index? -> Store.prune!(store) end)
    assert length(Path.wildcard(Path.join(store.root, "states/*.json"))) == 36
    assert length(Path.wildcard(Path.join(store.root, "manifests/*.json"))) == 65
    assert Store.covered?(store, keep)
  end

  defp project!(root, app, deps \\ "[]") do
    File.mkdir_p!(Path.join(root, "lib"))

    File.write!(Path.join(root, "mix.exs"), """
    defmodule #{Macro.camelize(app)}.MixProject do
      use Mix.Project
      def project do
        [app: :#{app}, version: "0.1.0", deps: #{deps}]
      end
    end
    """)

    File.write!(Path.join(root, "lib/#{app}.ex"), "# fixture\n")
  end

  defp workspace(root) do
    # Shell fixtures explicitly model compile without changing its source inputs.
    [
      root: root,
      projects: ["."],
      tasks: [
        deps_get: [args: ["deps.get"], read_only?: true],
        compile: [args: ["compile"], read_only?: true]
      ]
    ]
  end

  defp without_preflight(config) do
    Keyword.update!(config, :tasks, fn tasks ->
      Enum.map(tasks, fn {name, task} -> {name, Keyword.put(task, :preflight?, false)} end)
    end)
  end

  defp options(script) do
    [
      runner: @runner,
      command_mapper: fn command -> %{command | command: "sh", args: ["-c", script]} end
    ]
  end

  defp git!(root, args) do
    {output, status} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    assert status == 0, output
  end
end
