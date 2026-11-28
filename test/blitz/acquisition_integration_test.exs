defmodule Blitz.AcquisitionIntegrationTest do
  use ExUnit.Case, async: false

  alias Blitz.MixWorkspace.Impact

  @moduletag timeout: 180_000
  @quiet [announce?: false, emit_output?: false]

  test "same-scope readiness fetches once and deleted checkouts require real recovery" do
    fixture(fn root, config ->
      [compile, test] = Impact.run_many!(config, [:compile, :test], runner_opts: @quiet)
      assert tasks(compile) == ["deps_get", "compile"]
      assert tasks(test) == ["test"]
      assert File.regular?(Path.join(root, "mix.lock"))
      assert File.dir?(Path.join(root, "deps/local_dependency/.git"))

      assert [%{selected: 0, skipped: 1}, %{selected: 0, skipped: 1}] =
               Impact.run_many!(config, [:compile, :test], runner_opts: @quiet)

      File.rm_rf!(Path.join(root, "deps/local_dependency"))
      assert File.dir?(Path.join(root, "deps"))
      recovered = Impact.run!(config, :test, [], runner_opts: @quiet)
      assert "deps_get" in tasks(recovered)
      assert File.dir?(Path.join(root, "deps/local_dependency/.git"))

      File.rm_rf!(Path.join(root, "deps"))
      recovered = Impact.run!(config, :test, [], runner_opts: @quiet)
      assert "deps_get" in tasks(recovered)
      assert File.dir?(Path.join(root, "deps/local_dependency/.git"))
    end)
  end

  test "missing checkout recovery preserves unrelated project evidence" do
    fixture(fn consumer, config ->
      workspace = Path.dirname(consumer)
      sibling = Path.join(workspace, "sibling")
      File.mkdir_p!(Path.join(sibling, "test"))
      File.write!(Path.join(sibling, "mix.exs"), project_source("[]", :acquisition_sibling))
      File.write!(Path.join(sibling, "test/test_helper.exs"), "ExUnit.start()\n")

      config = Keyword.merge(config, root: workspace, projects: ["consumer", "sibling"])

      assert [%{selected: 3}, %{selected: 2}] =
               Impact.run_many!(config, [:compile, :test], runner_opts: @quiet)

      File.rm_rf!(Path.join(consumer, "deps/local_dependency"))

      assert [%{skipped: 1} = compile, %{skipped: 1} = test] =
               Impact.run_many!(config, [:compile, :test], runner_opts: @quiet)

      assert tasks(compile) == ["deps_get", "compile"]
      assert tasks(test) == ["test"]

      assert Enum.all?(
               compile.executed_results ++ test.executed_results,
               &(&1.project_path == "consumer")
             )
    end)
  end

  test "acquisition publishes its materialized post-lock identity" do
    fixture(fn root, config ->
      refute File.exists?(Path.join(root, "mix.lock"))
      first = Impact.run!(config, :deps_get, [], runner_opts: @quiet)

      assert [%{reusable: true, reuse_reason: "verified post-acquisition materialization"}] =
               first.executed_results

      assert %{selected: 0, skipped: 1} = Impact.run!(config, :deps_get, [], runner_opts: @quiet)

      [one, two] =
        Impact.run_many!(config, [:deps_get, :deps_get], force: true, runner_opts: @quiet)

      assert tasks(one) == ["deps_get"]
      assert tasks(two) == ["deps_get"]
    end)
  end

  test "a successful fake fetch fails a known missing prerequisite and blocks the dependent" do
    fixture(fn root, config ->
      Impact.run!(config, :deps_get, [], runner_opts: @quiet)
      File.rm_rf!(Path.join(root, "deps/local_dependency"))

      mapper = fn command ->
        if hd(command.args) == "deps.get" do
          %{command | command: "sh", args: ["-c", "true"]}
        else
          command
        end
      end

      error =
        assert_raise Blitz.Error, fn ->
          Impact.run!(config, :test, [],
            command_mapper: mapper,
            command_mapper_cache_key: "controlled missing-artifact fixture",
            runner_opts: @quiet
          )
        end

      assert [%{exit_code: 0, failure_kind: :startup_error}] = error.failures
      assert hd(error.failures).failure_reason =~ "required artifacts are missing"
      assert length(error.results) == 1

      refute File.exists?(
               Path.join(
                 root,
                 "_build/test/lib/acquisition_consumer/ebin/acquisition_consumer.app"
               )
             )
    end)
  end

  test "failed fetch blocks the consumer and records the real exit status" do
    fixture(fn root, config ->
      mapper = fn command ->
        if hd(command.args) == "deps.get" do
          %{command | command: "sh", args: ["-c", "exit 7"]}
        else
          command
        end
      end

      error =
        assert_raise Blitz.Error, fn ->
          Impact.run!(config, :test, [],
            command_mapper: mapper,
            command_mapper_cache_key: "controlled failed acquisition",
            runner_opts: @quiet
          )
        end

      assert [%{exit_code: 7, failure_kind: :exit}] = error.failures
      assert length(error.results) == 1

      refute File.exists?(
               Path.join(
                 root,
                 "_build/test/lib/acquisition_consumer/ebin/acquisition_consumer.app"
               )
             )
    end)
  end

  test "missing acquisition configuration and conflicting scopes are rejected" do
    fixture(fn _root, config ->
      no_fetch = Keyword.update!(config, :tasks, &Keyword.delete(&1, :deps_get))

      assert_raise Mix.Error, ~r/configure a :deps_get task/, fn ->
        Impact.plan(no_fetch, :test)
      end

      wrong_env =
        Keyword.update!(
          config,
          :tasks,
          &Keyword.put(&1, :deps_get, args: ["deps.get"], mix_env: "prod", preflight?: false)
        )

      assert_raise Mix.Error, ~r/conflicts/, fn -> Impact.plan(wrong_env, :test) end

      wrong_only =
        Keyword.update!(
          config,
          :tasks,
          &Keyword.put(&1, :deps_get, args: ["deps.get", "--only", "prod"], preflight?: false)
        )

      assert_raise Mix.Error, ~r/cannot cover/, fn -> Impact.plan(wrong_only, :test) end

      mapper = fn command ->
        if hd(command.args) == "deps.get",
          do: %{command | args: ["deps.get", "--only", "prod"]},
          else: command
      end

      assert_raise Mix.Error, ~r/cannot cover/, fn ->
        Impact.plan(config, :test, [],
          command_mapper: mapper,
          command_mapper_cache_key: "known conflicting scope"
        )
      end

      disabled =
        Keyword.update!(
          no_fetch,
          :tasks,
          &Keyword.put(&1, :test, args: ["test"], mix_env: "test", preflight?: false)
        )

      plan = Impact.plan(disabled, :test)
      assert Enum.map(plan.stages, & &1.task) == [:test]
    end)
  end

  test "known empty dependencies never fabricate an acquisition occurrence" do
    fixture(fn root, config ->
      File.write!(Path.join(root, "mix.exs"), project_source("[]"))

      File.write!(Path.join(root, "test/actual_test.exs"), """
      defmodule ActualTest do
        use ExUnit.Case
        test "actual validation", do: assert(1 + 1 == 2)
      end
      """)

      config = Keyword.update!(config, :tasks, &Keyword.delete(&1, :deps_get))

      assert %{selected: 1, skipped: 0, total: 1} =
               Impact.run!(config, :test, [], runner_opts: @quiet)

      refute File.exists?(Path.join(root, "deps"))
    end)
  end

  defp tasks(summary), do: Enum.map(summary.executed_results, & &1.task)

  defp fixture(fun) do
    base = Path.join(System.tmp_dir!(), "blitz acquisition #{System.unique_integer([:positive])}")
    root = Path.join(base, "consumer")
    remote = Path.join(base, "remote")
    File.mkdir_p!(Path.join(root, "test"))
    File.mkdir_p!(Path.join(remote, "lib"))

    try do
      File.write!(Path.join(remote, "mix.exs"), """
      defmodule LocalDependency.MixProject do
        use Mix.Project
        def project, do: [app: :local_dependency, version: "0.1.0", deps: []]
      end
      """)

      File.write!(
        Path.join(remote, "lib/local_dependency.ex"),
        "defmodule LocalDependency do\n  def value, do: 42\nend\n"
      )

      git!(remote, ["init", "--quiet"])
      git!(remote, ["add", "."])

      git!(remote, [
        "-c",
        "user.name=Blitz Test",
        "-c",
        "user.email=test@example.invalid",
        "-c",
        "commit.gpgsign=false",
        "commit",
        "--quiet",
        "-m",
        "Fixture"
      ])

      commit = git!(remote, ["rev-parse", "HEAD"]) |> String.trim()
      deps = "[{:local_dependency, git: #{inspect(remote)}, ref: #{inspect(commit)}}]"
      File.write!(Path.join(root, "mix.exs"), project_source(deps))
      File.write!(Path.join(root, "test/test_helper.exs"), "ExUnit.start()\n")

      File.write!(Path.join(root, "test/actual_test.exs"), """
      defmodule ActualTest do
        use ExUnit.Case
        test "actual dependency", do: assert(LocalDependency.value() == 42)
      end
      """)

      config = [
        root: root,
        projects: ["."],
        tasks: [
          deps_get: [args: ["deps.get"], preflight?: false],
          compile: [args: ["compile", "--warnings-as-errors"], mix_env: "test"],
          test: [args: ["test", "--seed", "0"], mix_env: "test"]
        ]
      ]

      fun.(root, config)
    after
      File.rm_rf!(base)
    end
  end

  defp project_source(deps, app \\ :acquisition_consumer) do
    """
    defmodule AcquisitionConsumer.MixProject do
      use Mix.Project
      def project, do: [app: #{inspect(app)}, version: "0.1.0", deps: #{deps}]
    end
    """
  end

  defp git!(root, args) do
    {output, status} = System.cmd("git", ["-C", root | args], stderr_to_stdout: true)
    assert status == 0, output
    output
  end
end
