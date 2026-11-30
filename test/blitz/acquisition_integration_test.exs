defmodule Blitz.AcquisitionIntegrationTest do
  use ExUnit.Case, async: true

  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestState.Store
  import Blitz.TestSupport.AcquisitionFixture

  @moduletag timeout: 180_000
  @quiet [announce?: false, emit_output?: false]

  test "ordinary execution shares real acquisition without writing evidence" do
    fixture(fn root, config ->
      assert :ok = Blitz.MixWorkspace.run!(config, :test, [], @quiet)
      assert File.regular?(Path.join(root, "mix.lock"))
      assert File.dir?(Path.join(root, "deps/local_dependency/.git"))
      refute File.exists?(Store.new(root).root)
    end)
  end

  test "same-scope readiness fetches once and deleted checkouts require real recovery" do
    fixture(fn root, config ->
      [compile, test] = Impact.run_many!(config, [:compile, :test], runner_opts: @quiet)
      assert tasks(compile) == ["deps_get", "compile"]
      assert tasks(test) == ["test"]
      assert File.regular?(Path.join(root, "mix.lock"))
      assert File.dir?(Path.join(root, "deps/local_dependency/.git"))

      assert [%{selected: 0, skipped: 1}, %{selected: 0, skipped: 1}] =
               Impact.run_many!(config, [:compile, :test], runner_opts: @quiet)

      File.rm!(Path.join(root, "mix.lock"))
      recovered = Impact.run!(config, :test, [], runner_opts: @quiet)
      assert "deps_get" in tasks(recovered)
      assert File.regular?(Path.join(root, "mix.lock"))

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

  test "materialized readiness shares one probe and verification starts a new read" do
    fixture(fn root, config ->
      assert %{selected: 1} = Impact.run!(config, :deps_get, [], runner_opts: @quiet)
      parent = self()

      sink = fn
        :materialization_probe, %{task: :compile} = fields ->
          send(parent, {:materialization_probe, fields.fresh?, fields.status})

        _event, _fields ->
          :ok
      end

      run = fn ->
        Impact.run_many_internal!(config, [:compile], [runner_opts: @quiet],
          event_sink: sink,
          profile?: true
        )
      end

      assert [%{selected: 1, skipped: 0}] = run.()
      assert_received {:materialization_probe, false, :ok}
      assert_received {:materialization_probe, true, :ok}
      refute_received {:materialization_probe, _, _}

      assert [%{selected: 0, skipped: 1}] = run.()
      assert_received {:materialization_probe, false, :ok}
      refute_received {:materialization_probe, _, _}

      File.rm_rf!(Path.join(root, "deps/local_dependency"))
      assert [%{selected: 2, skipped: 0} = recovered] = run.()
      assert tasks(recovered) == ["deps_get", "compile"]
      assert_received {:materialization_probe, false, :missing}
      assert_received {:materialization_probe, false, :ok}
      assert_received {:materialization_probe, true, :ok}
      # Preparation can resume after an inspector yields while resolving acquisition.
      refute_received {:materialization_probe, _, :ok}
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
end

defmodule Blitz.AcquisitionFailureTest do
  use ExUnit.Case, async: true

  alias Blitz.MixWorkspace.Impact
  import Blitz.TestSupport.AcquisitionFixture

  @moduletag timeout: 180_000
  @quiet [announce?: false, emit_output?: false]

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
end

defmodule Blitz.AcquisitionScopeTest do
  use ExUnit.Case, async: true

  alias Blitz.MixWorkspace.Impact
  import Blitz.TestSupport.AcquisitionFixture

  @moduletag timeout: 180_000
  @quiet [announce?: false, emit_output?: false]

  test "missing acquisition configuration and conflicting scopes are rejected" do
    fixture(fn _root, config ->
      no_fetch = Keyword.update!(config, :tasks, &Keyword.delete(&1, :deps_get))

      assert_raise Blitz.Error, fn ->
        Impact.run!(no_fetch, :test, [], runner_opts: @quiet)
      end

      wrong_env =
        Keyword.update!(
          config,
          :tasks,
          &Keyword.put(&1, :deps_get, args: ["deps.get"], mix_env: "prod", preflight?: false)
        )

      assert_raise Blitz.Error, fn -> Impact.run!(wrong_env, :test, [], runner_opts: @quiet) end

      wrong_only =
        Keyword.update!(
          config,
          :tasks,
          &Keyword.put(&1, :deps_get, args: ["deps.get", "--only", "prod"], preflight?: false)
        )

      assert_raise Blitz.Error, fn -> Impact.run!(wrong_only, :test, [], runner_opts: @quiet) end

      mapper = fn command ->
        if hd(command.args) == "deps.get",
          do: %{command | args: ["deps.get", "--only", "prod"]},
          else: command
      end

      assert_raise Blitz.Error, fn ->
        Impact.run!(config, :test, [],
          runner_opts: @quiet,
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
    fixture([], fn root, config ->
      config = Keyword.update!(config, :tasks, &Keyword.delete(&1, :deps_get))

      assert %{selected: 1, skipped: 0, total: 1} =
               Impact.run!(config, :test, [], runner_opts: @quiet)

      refute File.exists?(Path.join(root, "deps"))
    end)
  end
end
