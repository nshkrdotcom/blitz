defmodule Blitz.MixWorkspaceTest do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.WorkspaceFixture

  alias Blitz.MixWorkspace

  test "discovers projects in configured stable order" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "core/zulu")
      create_mix_project!(root, "core/alpha")
      create_mix_project!(root, "apps/bravo")
      create_mix_project!(root, "apps/able")
      File.mkdir_p!(Path.join(root, "apps/notes"))

      workspace =
        workspace_config(root,
          projects: [".", "core/*", "apps/*"]
        )

      assert MixWorkspace.project_paths(workspace) == [
               ".",
               "core/alpha",
               "core/zulu",
               "apps/able",
               "apps/bravo"
             ]

      assert MixWorkspace.package_paths(workspace) == [
               "core/alpha",
               "core/zulu",
               "apps/able",
               "apps/bravo"
             ]
    end)
  end

  test "builds task args with color support and respects explicit color flags" do
    workspace = workspace_config("/tmp/workspace")

    assert MixWorkspace.task_args(workspace, :test, ["--seed", "0"]) == [
             "test",
             "--color",
             "--seed",
             "0"
           ]

    assert MixWorkspace.task_args(workspace, :test, ["--no-color", "--seed", "0"]) == [
             "test",
             "--no-color",
             "--seed",
             "0"
           ]

    assert MixWorkspace.task_args(workspace, :compile, []) == [
             "compile",
             "--warnings-as-errors"
           ]
  end

  @tag :ansi_regression
  test "does not inject a color flag over a configured color flag" do
    for flag <- ["--color", "--no-color"] do
      workspace =
        workspace_config("/tmp/workspace",
          tasks: [test: [args: ["test", flag], color: true]]
        )

      assert MixWorkspace.task_args(workspace, :test, []) == ["test", flag]
    end
  end

  test "builds isolated command env and merges task-specific env" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, "apps/demo")

      workspace =
        workspace_config(root,
          tasks: [
            deps_get: [args: ["deps.get"], preflight?: false],
            test: [
              args: ["test"],
              mix_env: "test",
              color: true,
              env: &test_database_env/1
            ]
          ]
        )

      env = MixWorkspace.command_env(workspace, "apps/demo", :test) |> Map.new()
      project_root = Path.join(root, "apps/demo")

      assert env["MIX_DEPS_PATH"] == Path.join(project_root, "deps")
      assert env["MIX_BUILD_PATH"] == Path.join(project_root, "_build/test")
      refute Map.has_key?(env, "MIX_LOCKFILE")
      refute Map.has_key?(env, "HEX_HOME")
      assert env["HEX_API_KEY"] == nil

      assert env["PGDATABASE"] ==
               MixWorkspace.hashed_project_name("workspace_test", "apps/demo", max_bytes: 63)

      isolated_hex =
        workspace_config(root,
          isolation: [hex_home: "_build/hex"]
        )

      hex_env = MixWorkspace.command_env(isolated_hex, "apps/demo", :test) |> Map.new()
      assert hex_env["HEX_HOME"] == Path.join(project_root, "_build/hex")
    end)
  end

  test "unknown isolation config keys are rejected" do
    workspace =
      workspace_config("/tmp/workspace",
        isolation: [deps_pathz: false]
      )

    error =
      assert_raise Mix.Error, fn ->
        MixWorkspace.load!(workspace)
      end

    assert error.message =~ "unknown isolation config key :deps_pathz"
    assert error.message =~ "build_path, deps_path, hex_home, unset_env"
  end

  test "unknown task config keys are rejected" do
    workspace =
      workspace_config("/tmp/workspace",
        tasks: [
          test: [argz: ["test"]]
        ]
      )

    error =
      assert_raise Mix.Error, fn ->
        MixWorkspace.load!(workspace)
      end

    assert error.message =~ "unknown tasks.test config key :argz"

    assert error.message =~
             "args, cache?, cache_key, color, env, env_keys, mix_env, preflight?, read_only?, required_outputs, resources"
  end

  test "unknown top-level workspace config keys are rejected" do
    workspace = workspace_config("/tmp/workspace") ++ [paralelism: []]

    error =
      assert_raise Mix.Error, fn ->
        MixWorkspace.load!(workspace)
      end

    assert error.message =~ "unknown workspace config key :paralelism"
    assert error.message =~ "isolation, projects, root, tasks"
  end

  test "normalized workspace maps stay accepted on re-entry" do
    workspace = MixWorkspace.load!(blitz_workspace: workspace_config("/tmp/workspace"))
    assert workspace == MixWorkspace.load!(workspace)
    assert workspace.tasks.test.resources == %{}
  end

  test "obsolete workspace scheduling configuration is rejected" do
    workspace = workspace_config("/tmp/workspace", parallelism: [base: [test: 2]])

    assert_raise Mix.Error, ~r/unknown workspace config key :parallelism/, fn ->
      MixWorkspace.load!(workspace)
    end
  end

  test "inherit mix_env uses current Mix env without reading OS env" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, "apps/demo")

      workspace =
        workspace_config(root,
          tasks: [
            deps_get: [args: ["deps.get"], preflight?: false],
            compile: [args: ["compile"], mix_env: :inherit]
          ]
        )

      env = MixWorkspace.command_env(workspace, "apps/demo", :compile) |> Map.new()

      assert env["MIX_ENV"] == "test"
      assert env["MIX_BUILD_PATH"] == Path.join([root, "apps/demo", "_build/test"])
    end)
  end

  test "normalizes explicit environment duplicates with last-wins nil unset" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")

      workspace =
        workspace_config(root,
          tasks: [
            test: [
              args: ["test"],
              env: [{"CUSTOM", "first"}, {"CUSTOM", nil}, {"MIX_ENV", "prod"}]
            ]
          ]
        )

      env = MixWorkspace.command_env(workspace, ".", :test)
      assert Enum.count(env, fn {key, _} -> key == "CUSTOM" end) == 1
      assert Map.new(env)["CUSTOM"] == nil
      assert Map.new(env)["MIX_ENV"] == "prod"
    end)
  end

  test "duplicate symlink project aliases fail configuration" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, "apps/demo")
      File.ln_s!(Path.join(root, "apps/demo"), Path.join(root, "alias"))

      assert_raise Mix.Error, ~r/duplicate workspace directory aliases/, fn ->
        MixWorkspace.project_paths(workspace_config(root, projects: ["apps/demo", "alias"]))
      end
    end)
  end
end

defmodule Blitz.MixWorkspacePreflightTest do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.WorkspaceFixture

  alias Blitz.MixWorkspace

  test "discovers and plans a project outside the workspace root" do
    with_tmp_workspace(fn root ->
      external_root = root <> "_external"
      sibling_root = Path.join(external_root, "sibling")

      try do
        create_mix_project!(root, ".")
        create_mix_project!(sibling_root, ".")

        workspace = workspace_config(root, projects: [".", Path.join(external_root, "*")])

        assert MixWorkspace.project_paths(workspace) == [".", sibling_root]

        external_command =
          workspace
          |> MixWorkspace.plan(:compile, [])
          |> List.last()
          |> Map.fetch!(:commands)
          |> Enum.find(&(&1.id == sibling_root))

        assert external_command.cd == sibling_root
        assert Map.new(external_command.env)["MIX_DEPS_PATH"] == Path.join(sibling_root, "deps")
      after
        File.rm_rf!(external_root)
      end
    end)
  end

  test "empty dependency declarations need no preflight even when a deps directory is absent" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".", mix_lock?: true)
      create_mix_project!(root, "apps/alpha", mix_lock?: true)
      create_mix_project!(root, "apps/bravo", mix_lock?: true, deps?: true)

      workspace =
        workspace_config(root,
          tasks: [
            deps_get: [
              args: ["deps.get"],
              preflight?: false,
              resources: [cpu: 1, memory_mib: 128]
            ],
            test: [args: ["test"], resources: [cpu: 3, memory_mib: 1024]]
          ]
        )

      assert [%{task: :test, commands: tests}] = MixWorkspace.plan(workspace, :test)

      assert Enum.map(tests, & &1.id) == [".", "apps/alpha", "apps/bravo"]
      assert Enum.all?(tests, &(&1.resources.cpu == 3 and &1.resources.memory_mib == 1024))
    end)
  end

  test "ordinary preflight does not inspect when its memory reservation cannot fit" do
    with_tmp_workspace(fn root ->
      File.write!(Path.join(root, "mix.exs"), """
      defmodule BoundedPreflight.MixProject do
        use Mix.Project
        def project do
          [app: :bounded_preflight, version: "0.1.0", deps: [{:missing, "~> 1.0"}]]
        end
      end
      """)

      workspace =
        workspace_config(root,
          projects: ["."],
          tasks: [help: [args: ["help"], mix_env: :dev, resources: [cpu: 1, memory_mib: 128]]]
        )

      assert [%{task: :help}] = MixWorkspace.plan(workspace, :help)

      assert :ok =
               MixWorkspace.run!(workspace, :help, [],
                 budget: [memory_mib: 128],
                 announce?: false,
                 emit_output?: false
               )
    end)
  end
end

defmodule Blitz.MixWorkspaceExecutionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO
  import Blitz.TestSupport.WorkspaceFixture

  alias Blitz.MixWorkspace

  test "runs mix test across the workspace with prefixed colored output" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".", tests?: true)
      create_mix_project!(root, "apps/alpha", tests?: true)

      workspace =
        workspace_config(root,
          projects: [".", "apps/*"]
        )

      output =
        capture_io(fn ->
          assert :ok = MixWorkspace.run!(workspace, :test, [])
        end)

      assert output =~ "==> .: mix test --color"
      assert output =~ "==> apps/alpha: mix test --color"
      assert output =~ "\e["
    end)
  end

  test "runner options propagate through the four-argument workspace API" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".", tests?: true)
      workspace = workspace_config(root, projects: ["."])

      assert capture_io(fn ->
               assert :ok =
                        MixWorkspace.run!(workspace, :test, ["--seed", "0"],
                          announce?: false,
                          emit_output?: false
                        )
             end) == ""

      assert_raise ArgumentError, fn -> MixWorkspace.run!(workspace, :test, [], workers: 2) end
    end)
  end

  test "ordinary tasks without prerequisite or proof work do not evaluate configuration separately" do
    with_tmp_workspace(fn root ->
      for {projects, reader?} <- [{["single"], false}, {["alpha", "beta"], true}] do
        for project <- projects do
          create_mix_project!(root, project)
          dir = Path.join(root, project)
          path = Path.join(dir, "mix.exs")

          source =
            String.replace(File.read!(path), "def project do", """
            def project do
              if Code.ensure_loaded?(Blitz.MixWorkspace.IsolatedInspector) do
                File.write!(Path.join(__DIR__, "inspected"), "inspected")
              end
            """)

          File.write!(path, source)
          File.write!(Path.join(dir, "lib/value.ex"), "defmodule DirectWorkspaceValue do\nend\n")
        end

        workspace =
          workspace_config(root,
            projects: projects,
            tasks: [
              compile: [
                args: ["compile"],
                mix_env: :dev,
                preflight?: false,
                read_only?: reader?,
                resources: [cpu: 1, memory_mib: 256]
              ]
            ]
          )

        assert :ok =
                 MixWorkspace.run!(workspace, :compile, [],
                   announce?: false,
                   emit_output?: false
                 )

        for project <- projects do
          dir = Path.join(root, project)

          assert Path.wildcard(Path.join(dir, "_build/dev/**/Elixir.DirectWorkspaceValue.beam")) !=
                   []

          refute File.exists?(Path.join(dir, "inspected"))
        end
      end
    end)
  end

  test "generic mix task can run multiple workspace stages in one process" do
    with_tmp_workspace(fn root ->
      File.mkdir_p!(Path.join(root, "lib"))

      File.write!(
        Path.join(root, ".formatter.exs"),
        "[inputs: [\"{mix,.formatter}.exs\", \"lib/**/*.{ex,exs}\"]]\n"
      )

      File.write!(
        Path.join(root, "mix.exs"),
        """
        defmodule SampleWorkspace.MixProject do
          use Mix.Project

          def project do
            [
              app: :sample_workspace,
              version: "0.1.0",
              elixir: "~> 1.18",
              deps: [{:blitz, path: #{inspect(File.cwd!())}}],
              blitz_workspace: [
                root: __DIR__,
                projects: ["."],
                tasks: [
                  format: [args: ["format"]],
                  compile: [args: ["compile", "--warnings-as-errors"]]
                ]
              ]
            ]
          end
        end
        """
      )

      File.write!(
        Path.join(root, "lib/sample_workspace.ex"),
        """
        defmodule SampleWorkspace do
          def ok?, do: true
        end
        """
      )

      {output, 0} =
        System.cmd(
          "mix",
          [
            "run",
            "-e",
            ~s|Mix.Task.run("blitz.workspace", ["format"]); Mix.Task.run("blitz.workspace", ["compile"])|
          ],
          cd: root,
          stderr_to_stdout: true
        )

      assert output =~ "==> .: mix format"
      assert output =~ "==> .: mix compile --warnings-as-errors"
    end)
  end
end

defmodule Blitz.MixWorkspaceGlobalStateTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Blitz.TestSupport.WorkspaceFixture

  alias Blitz.MixWorkspace
  alias Blitz.TestSupport.Fixture

  # These cases intentionally change parent VM environment or ANSI settings.

  test "configured mix_env sets the actual child Mix.env() even under conflicting inherited MIX_ENV" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, "apps/demo")

      workspace =
        workspace_config(root,
          projects: ["apps/demo"],
          tasks: [
            deps_get: [args: ["deps.get"], preflight?: false],
            probe_env: [
              args: [
                "run",
                "--no-start",
                "--no-compile",
                "-e",
                "IO.puts(\"ENV=\" <> to_string(Mix.env()))"
              ],
              mix_env: "prod",
              preflight?: false
            ]
          ]
        )

      previous = System.get_env("MIX_ENV")
      System.put_env("MIX_ENV", "dev")

      try do
        [%{commands: [command]}] = MixWorkspace.plan(workspace, :probe_env)

        assert {:ok, [[result]]} =
                 Blitz.run([%{commands: [command]}], announce?: false, emit_output?: false)

        assert "ENV=prod" in result.output_tail

        assert Map.new(command.env)["MIX_BUILD_PATH"] ==
                 Path.join([root, "apps/demo", "_build/prod"])
      after
        if is_nil(previous),
          do: System.delete_env("MIX_ENV"),
          else: System.put_env("MIX_ENV", previous)
      end
    end)
  end

  @tag :ansi_regression
  test "preserves explicit ANSI emitted by the exact Mix child invocation" do
    with_tmp_workspace(fn root ->
      workspace = ansi_workspace(root)
      [%{commands: [command]}] = MixWorkspace.plan(workspace, :test)
      output_path = Path.join(root, "command.log")
      command = %{command | output_path: output_path}

      with_ansi(true, fn ->
        output =
          capture_io(fn ->
            assert [[result]] = Blitz.run!([%{commands: [command]}], prefix_output?: false)
            assert result.command == "mix"
            assert result.args == ["test"]
            assert Enum.any?(result.output_tail, &String.contains?(&1, "\e[33mansi probe\e[0m"))
          end)

        assert output =~ "\e[33mansi probe\e[0m"
        assert File.read!(output_path) =~ "\e[33mansi probe\e[0m"
      end)
    end)
  end

  @tag :ansi_regression
  test "presentation and parent ANSI settings never rewrite executable argv or env" do
    with_tmp_workspace(fn root ->
      workspace = ansi_workspace(root)

      for {ansi?, args, emit?} <- [
            {false, [], true},
            {true, ["--no-color"], true},
            {true, [], false}
          ] do
        expected_args = ["test" | args]

        with_ansi(ansi?, fn ->
          command = MixWorkspace.command(workspace, ".", :test, args)

          unconfigured = put_in(workspace, [:tasks, :test, :env], [])
          plain = MixWorkspace.command(unconfigured, ".", :test, args)

          refute Enum.any?(plain.env, fn {key, _value} ->
                   key in ["ERL_FLAGS", "ELIXIR_ERL_OPTIONS"]
                 end)

          expected_env =
            Map.merge(
              Map.new(plain.env),
              Map.new(Fixture.child_env())
            )

          assert Map.new(command.env) == expected_env

          output =
            capture_io(fn ->
              assert [[result]] =
                       Blitz.run!([%{commands: [command]}], announce?: false, emit_output?: emit?)

              assert result.command == "mix"
              assert result.args == expected_args
              assert Enum.any?(result.output_tail, &String.contains?(&1, "\e[33mansi probe\e[0m"))
            end)

          if emit?, do: assert(output =~ "ansi probe"), else: assert(output == "")
        end)
      end
    end)
  end
end
