defmodule Blitz.TestStateTest do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.StateFixture
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestState.Git
  alias Blitz.TestState.Store

  @quiet [announce?: false, emit_output?: false]

  test "warm execution re-evaluates the mapper and returns one summary per specification" do
    workspace(fn root, config ->
      config = read_only_tasks(config, [:compile, :test, :docs, :dialyzer, :credo])
      parent = self()

      mapper = fn command ->
        send(parent, {:mapped, command.id})
        noop(command)
      end

      opts = [
        command_mapper: mapper,
        command_mapper_cache_key: "stable fixture v2",
        runner_opts: @quiet
      ]

      specs = [:compile, {:test, [], [only_projects: []]}, :test]
      empty = %{selected: 0, skipped: 0, total: 0, executed_results: []}

      assert [%{selected: 1}, ^empty, %{selected: 1}] = Impact.run_many!(config, specs, opts)
      assert_received {:mapped, "."}
      flush_mapped()

      assert [
               %{selected: 0, skipped: 1, total: 1, executed_results: []},
               ^empty,
               %{selected: 0, skipped: 1, total: 1, executed_results: []}
             ] =
               Impact.run_many!(config, specs, opts)

      assert_received {:mapped, "."}
      refute File.exists?(Path.join(Store.new(root).root, "baselines"))
      refute File.exists?(Path.join(Store.new(root).root, "manifests"))
    end)
  end

  test "a failed project discards its suffix while independent sparse stages continue" do
    workspace(fn root, config ->
      create_project(root, "apps/alpha")

      config =
        config
        |> read_only_tasks([:compile, :docs, :test, :credo])
        |> Keyword.put(:projects, [".", "apps/alpha"])

      for project <- [".", "apps/alpha"], do: File.mkdir_p!(Path.join([root, project, "_build"]))

      mapper = fn command ->
        task = hd(command.args)
        marker = Path.join(command.cd, "_build/frontier")

        script =
          if command.id == "." and task == "compile",
            do: "exit 7",
            else: "printf '%s\\n' \"$1\" >> \"$2\""

        %{command | command: "sh", args: ["-c", script, "sh", task, marker]}
      end

      specs = [
        :compile,
        {:docs, [], [only_projects: ["."]]},
        {:test, [], [only_projects: ["apps/alpha"]]},
        :credo
      ]

      error =
        assert_raise Blitz.Error, fn ->
          Impact.run_many!(config, specs,
            command_mapper: mapper,
            runner_opts: @quiet ++ [fail_fast?: false, budget: [cpu: 2]]
          )
        end

      assert [%{id: ".", exit_code: 7}] = error.failures
      assert length(error.results) == 4
      refute File.exists?(Path.join(root, "_build/frontier"))
      assert File.read!(Path.join(root, "apps/alpha/_build/frontier")) == "compile\ntest\ncredo\n"
    end)
  end

  test "an opaque callback fences later preparation after an earlier chain advances" do
    workspace(fn root, config ->
      create_project(root, "apps/alpha")

      config =
        config
        |> read_only_tasks([:compile, :test, :credo])
        |> Keyword.put(:projects, [".", "apps/alpha"])

      File.mkdir_p!(Path.join(root, "_build"))
      before_writer = Path.join(root, "_build/before-writer")
      after_writer = Path.join(root, "_build/after-writer")

      mapper = fn command ->
        case hd(command.args) do
          "test" ->
            %{command | command: "sh", args: ["-c", "touch \"$1\"", "sh", before_writer]}

          "docs" ->
            assert File.regular?(before_writer)
            %{command | command: "sh", args: ["-c", "touch \"$1\"", "sh", after_writer]}

          "credo" ->
            assert File.regular?(after_writer)
            noop(command)

          "compile" ->
            noop(command)
        end
      end

      specs = [
        {:compile, [], [only_projects: ["."]]},
        {:test, [], [only_projects: ["."]]},
        {:docs, [], [only_projects: ["apps/alpha"]]},
        {:credo, [], [only_projects: ["."]]}
      ]

      summaries =
        Impact.run_many!(config, specs,
          command_mapper: mapper,
          runner_opts: @quiet ++ [budget: [cpu: 2]]
        )

      assert Enum.map(summaries, & &1.selected) == [1, 1, 1, 1]
      assert File.regular?(after_writer)
    end)
  end

  test "workspace membership is fixed for one pipeline and rediscovered for the next" do
    workspace(fn root, config ->
      create_project(root, "apps/alpha")

      config =
        config
        |> read_only_tasks([:compile])
        |> Keyword.put(:projects, ["apps/*"])

      writer = fn command ->
        create_project(root, "apps/bravo")
        noop(command)
      end

      validation = [command_mapper: &noop/1, command_mapper_cache_key: "membership fixture"]

      specs = [{:docs, [], [command_mapper: writer]}, {:compile, [], validation}]

      assert [
               %{selected: 1, total: 1},
               %{selected: 1, total: 1, executed_results: [%{reusable: true}]}
             ] = Impact.run_many!(config, specs, runner_opts: @quiet)

      opts = Keyword.put(validation, :runner_opts, @quiet)

      # The new project was not part of the first invocation. The next
      # invocation discovers it and changes even alpha's workspace identity.
      assert %{selected: 2, skipped: 0, total: 2} = Impact.run!(config, :compile, [], opts)
      assert %{selected: 0, skipped: 2, total: 2} = Impact.run!(config, :compile, [], opts)
    end)
  end

  test "workspace identity distinguishes mapper contracts within the same pipeline" do
    workspace(fn _root, config ->
      config = read_only_tasks(config, [:compile])

      specs =
        for key <- ["contract-a", "contract-b"] do
          {:compile, [], [command_mapper: &noop/1, command_mapper_cache_key: key]}
        end

      summaries = Impact.run_many!(config, specs, runner_opts: @quiet)

      assert [
               %{selected: 1, executed_results: [first]},
               %{selected: 1, executed_results: [second]}
             ] = summaries

      assert first.reusable and second.reusable
      refute first.workspace_state_hash == second.workspace_state_hash

      assert [%{selected: 0, skipped: 1}, %{selected: 0, skipped: 1}] =
               Impact.run_many!(config, specs, runner_opts: @quiet)
    end)
  end

  test "empty live selections return summaries without starting resource admission" do
    workspace(fn _root, config ->
      empty = %{selected: 0, skipped: 0, total: 0, executed_results: []}
      specs = [{:compile, [], [only_projects: []]}, {:test, [], [only_projects: []]}]
      provider = %{detect: fn _ -> raise "no selected commands" end}

      assert [^empty, ^empty] =
               Impact.run_many_internal!(config, specs, [runner_opts: @quiet], provider: provider)
    end)
  end

  test "unkeyed mapper cannot inherit evidence from a same-name closure" do
    workspace(fn _root, config ->
      for code <- ["true", "printf changed"] do
        mapper = fn command -> %{command | command: "sh", args: ["-c", code]} end

        assert %{selected: 1, skipped: 0, executed_results: [%{reusable: false}]} =
                 Impact.run!(config, :compile, [], command_mapper: mapper, runner_opts: @quiet)
      end
    end)
  end

  test "warm evidence is rechecked after a ready-boundary callback changes inputs" do
    workspace(fn root, config ->
      config = read_only_tasks(config, [:compile, :test, :docs, :dialyzer, :credo])
      counter = :ets.new(:ready_boundary_callback, [:set, :public])
      :ets.insert(counter, [{:calls, 0}, {:armed, false}])

      mapper = fn command ->
        calls = :ets.update_counter(counter, :calls, 1)

        if :ets.lookup_element(counter, :armed, 2) and calls == 1 do
          File.write!(Path.join(root, "lib/sample.ex"), "# changed at ready boundary\n")
        end

        noop(command)
      end

      opts = [
        command_mapper: mapper,
        command_mapper_cache_key: "ready boundary fixture",
        runner_opts: @quiet
      ]

      try do
        assert %{selected: 1} = Impact.run!(config, :compile, [], opts)
        :ets.insert(counter, [{:calls, 0}, {:armed, true}])
        assert %{selected: 1, skipped: 0} = Impact.run!(config, :compile, [], opts)
      after
        :ets.delete(counter)
      end
    end)
  end

  test "materialized prerequisites do not create an extra mapper call" do
    workspace(fn root, config ->
      config = read_only_tasks(config, [:compile, :test, :docs, :dialyzer, :credo])
      config = put_task(config, :compile, args: ["compile"], preflight?: true)
      counter = :ets.new(:preflight_boundary_callback, [:set, :public])
      :ets.insert(counter, [{:calls, 0}, {:armed, false}])

      mapper = fn command ->
        calls = :ets.update_counter(counter, :calls, 1)

        if :ets.lookup_element(counter, :armed, 2) and calls == 1 do
          File.write!(Path.join(root, "lib/sample.ex"), "# changed after preflight\n", [:append])
        end

        command
      end

      opts = [
        command_mapper: mapper,
        command_mapper_cache_key: "preflight boundary fixture",
        runner_opts: @quiet
      ]

      assert %{selected: 1, skipped: 0} = Impact.run!(config, :compile, [], opts)
      assert %{selected: 0, skipped: 1} = Impact.run!(config, :compile, [], opts)
      :ets.insert(counter, [{:calls, 0}, {:armed, true}])
      assert %{selected: 1, skipped: 0} = Impact.run!(config, :compile, [], opts)
      assert :ets.lookup_element(counter, :calls, 2) == 1
    end)
  end

  test "changing explicit mapper key changes identity" do
    workspace(fn _root, config ->
      config = read_only_tasks(config, [:compile, :test, :docs, :dialyzer, :credo])
      opts = [command_mapper: &noop/1, command_mapper_cache_key: "v1"]
      before = decision(config, :compile, ".", opts)

      after_key =
        decision(config, :compile, ".", Keyword.put(opts, :command_mapper_cache_key, "v2"))

      assert is_binary(before.task_state_hash)
      refute before.task_state_hash == after_key.task_state_hash
    end)
  end

  test "only the exact current record authorizes a skip; missing and corrupt records run" do
    workspace(fn root, config ->
      seed!(config, [:compile])
      state = decision(config, :compile, ".")
      assert state.decision == :skip, inspect(state)
      assert state.coverage_source == :exact_task_state
      refute Map.has_key?(state, :baseline_available?)
      path = Store.record_path(Store.new(root), Impact.expected_identity(state))
      File.rm!(path)
      assert decision(config, :compile, ".").decision == :run
      File.write!(path, ~s({"status":"passed","output":"fake hash"))
      assert decision(config, :compile, ".").decision == :run
    end)
  end

  test "a clean workspace root does not hide an external sibling edit" do
    workspace(fn root, config ->
      sibling = root <> "_sibling"

      try do
        create_project(sibling, ".")
        init_git(root)
        init_git(sibling)
        config = Keyword.put(config, :projects, [".", sibling])
        seed!(config, [:compile])
        File.write!(Path.join(sibling, "lib/sample.ex"), "# sibling changed\n")
        refute Git.metadata(root).dirty?
        assert decision(config, :compile, sibling).decision == :run
        assert decision(config, :compile, ".").decision == :skip
      after
        File.rm_rf!(sibling)
      end
    end)
  end
end

defmodule Blitz.TestState2Test do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.StateFixture
  alias Blitz.MixWorkspace.Impact
  alias Blitz.MixWorkspace.ImpactPolicy

  @quiet [announce?: false, emit_output?: false]

  test "explicit invalid Git base cannot reuse a matching exact hash" do
    workspace(fn root, config ->
      init_git(root)
      seed!(config, [:compile])
      result = decision(config, :compile, ".", base: "this-ref-does-not-exist")
      assert result.decision == :run
      assert result.coverage_source == :unknown_inputs
      assert result.task_state_hash == nil
    end)
  end

  test "malformed lock is unknown, never a stable empty dependency identity" do
    workspace(fn root, config ->
      seed!(config, [:compile])
      File.write!(Path.join(root, "mix.lock"), "this is not a literal map")
      result = decision(config, :compile, ".")
      assert result.decision == :run
      assert result.task_state_hash == nil
      assert result.coverage_source == :unknown_inputs
    end)
  end

  test "operator overlays require explicit policy and apply to custom task keys too" do
    workspace(fn root, config ->
      File.write!(Path.join(root, ".gitignore"), ".mix_workspace_ops/\n")
      init_git(root)
      overlay = Path.join(root, ".mix_workspace_ops/sources.tsv")
      File.mkdir_p!(Path.dirname(overlay))

      config =
        put_task(config, :custom,
          args: ["custom"],
          cache_key: "consumer validation",
          read_only?: true,
          preflight?: false
        )

      plain = decision(config, :compile, ".").task_state_hash
      opts = [impact_policy: [workspace_invalidators: [".mix_workspace_ops/sources.tsv"]]]
      explicit = decision(config, :compile, ".", opts).task_state_hash
      custom = decision(config, :custom, ".", opts).task_state_hash
      File.write!(overlay, "source\tchanged\n")
      assert decision(config, :compile, ".").task_state_hash == plain
      refute decision(config, :compile, ".", opts).task_state_hash == explicit
      refute decision(config, :custom, ".", opts).task_state_hash == custom
    end)
  end

  test "root mix.exs remains a generic invalidator for every configured task" do
    workspace(fn root, config ->
      create_project(root, "apps/demo")
      config = Keyword.put(config, :projects, ["apps/demo"])
      seed!(config, [:compile, :test])
      File.write!(Path.join(root, "mix.exs"), project_source("sample", "[]", "0.2.0"))

      for task <- [:compile, :test],
          do: assert(decision(config, task, "apps/demo").decision == :run)
    end)
  end

  test "resource profiles and presentation options are excluded at every semantic layer" do
    workspace(fn _root, config ->
      seed!(config, [:compile])
      before = decision(config, :compile, ".")

      config =
        put_task(config, :compile,
          args: ["compile"],
          preflight?: false,
          resources: [cpu: 64, memory_mib: 999_999, priority: 25]
        )

      after_resources =
        decision(config, :compile, ".",
          runner_opts: [
            budget: [cpu: 1],
            timeout: 1,
            announce?: false,
            emit_output?: false,
            diagnostics: :trace
          ]
        )

      assert after_resources.task_state_hash == before.task_state_hash
      assert after_resources.decision == :skip

      assert %{selected: 0, skipped: 1} =
               Impact.run!(config, :compile, [],
                 runner_opts: Keyword.put(@quiet, :budget, cpu: 1, memory_mib: 512)
               )
    end)
  end

  test "effective env argv and callback key participate in identity" do
    workspace(fn _root, config ->
      one =
        put_task(config, :compile,
          args: ["compile"],
          env: [{"X", "one"}, {"X", nil}],
          preflight?: false
        )

      same = put_task(config, :compile, args: ["compile"], env: [{"X", nil}], preflight?: false)

      changed =
        put_task(config, :compile,
          args: ["compile", "--force"],
          env: [{"X", nil}],
          preflight?: false
        )

      assert decision(one, :compile, ".").task_state_hash ==
               decision(same, :compile, ".").task_state_hash

      refute decision(same, :compile, ".").task_state_hash ==
               decision(changed, :compile, ".").task_state_hash

      unkeyed =
        put_task(config, :compile, args: ["compile"], env: fn _ -> [] end, preflight?: false)

      assert decision(unkeyed, :compile, ".").coverage_source == :uncacheable

      keyed =
        put_task(config, :compile,
          args: ["compile"],
          env: fn _ -> [] end,
          cache_key: "v1",
          preflight?: false
        )

      assert decision(keyed, :compile, ".").classification.reusable?
    end)
  end

  test "format validators accept extra paths but never migrate or ambiguous writing options" do
    assert ImpactPolicy.check_format?([
             "--check-formatted",
             "lib/a.ex",
             "--dot-formatter",
             ".formatter.exs"
           ])

    assert ImpactPolicy.check_format?(["--check-formatted=true", "lib/*.ex"])
    refute ImpactPolicy.check_format?(["--check-formatted", "--migrate"])
    refute ImpactPolicy.check_format?(["--check-formatted", "--unknown-write-option"])
    refute ImpactPolicy.check_format?(["--check-formatted=false"])

    workspace(fn _root, config ->
      mutating =
        put_task(config, :format,
          args: ["format"],
          cache_key: "cannot-authorize-writer",
          preflight?: false
        )

      assert decision(mutating, :format, ".").coverage_source == :uncacheable
    end)
  end

  test "external formatter targets need declared inputs and mutations have global scope" do
    workspace(fn root, config ->
      create_project(root, "apps/one")
      create_project(root, "apps/two")
      config = Keyword.put(config, :projects, ["apps/one", "apps/two"])

      checked =
        put_task(config, :format,
          args: ["format", "--check-formatted", "../two/lib/sample.ex"],
          preflight?: false
        )

      result = decision(checked, :format, "apps/one")
      refute result.classification.reusable?
      assert result.classification.kind == :validation
      assert result.classification.unknown_read_scope?

      declared =
        decision(checked, :format, "apps/one",
          impact_policy: [workspace_invalidators: ["apps/two/lib/sample.ex"]]
        )

      assert declared.classification.reusable?
      assert declared.classification.unknown_read_scope?

      mutable =
        put_task(config, :format, args: ["format", "../two/lib/sample.ex"], preflight?: false)

      assert decision(mutable, :format, "apps/one").classification.kind == :opaque_writer
    end)
  end

  test "aggregate documentation inputs also cover an explicitly keyed custom validator" do
    workspace(fn root, config ->
      config = read_only_tasks(config, [:compile, :test, :docs, :dialyzer, :credo])
      create_project(root, "apps/other")
      config = Keyword.put(config, :projects, [".", "apps/other"])

      opts = [
        only_projects: ["."],
        command_mapper: &noop/1,
        command_mapper_cache_key: "aggregate docs validation",
        runner_opts: @quiet,
        impact_policy: [aggregate_docs_projects: ["."]]
      ]

      assert %{selected: 1} = Impact.run!(config, :docs, [], opts)
      assert decision(config, :docs, ".", opts).decision == :skip
      File.write!(Path.join(root, "apps/other/README.md"), "# changed aggregate documentation\n")
      assert decision(config, :docs, ".", opts).decision == :run
    end)
  end
end

defmodule Blitz.TestState3Test do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.StateFixture
  import ExUnit.CaptureIO
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestState.Store

  @quiet [announce?: false, emit_output?: false]

  test "a forced failed attempt revokes the prior exact pass" do
    workspace(fn root, config ->
      config = read_only_tasks(config, [:compile, :test, :docs, :dialyzer, :credo])
      marker = root <> ".failure"
      on_exit(fn -> File.rm(marker) end)

      mapper = fn command ->
        %{command | command: "sh", args: ["-c", "test ! -e \"$1\"", "check", marker]}
      end

      opts = [
        command_mapper: mapper,
        command_mapper_cache_key: "failure fixture",
        runner_opts: @quiet
      ]

      assert %{selected: 1} = Impact.run!(config, :test, [], opts)
      assert decision(config, :test, ".", opts).decision == :skip
      File.write!(marker, "fail")

      assert_raise Blitz.Error, fn ->
        Impact.run!(config, :test, [], Keyword.put(opts, :force, true))
      end

      assert decision(config, :test, ".", opts).decision == :run
    end)
  end

  test "successful exit after changing an input is audited as non-reusable" do
    workspace(fn root, config ->
      config = read_only_tasks(config, [:compile, :test, :docs, :dialyzer, :credo])
      source = Path.join(root, "lib/sample.ex")

      mapper = fn command ->
        %{
          command
          | command: "sh",
            args: ["-c", "printf '\\n# changed\\n' >> \"$1\"", "write", source]
        }
      end

      opts = [
        command_mapper: mapper,
        command_mapper_cache_key: "mutation detection fixture",
        runner_opts: @quiet
      ]

      assert %{executed_results: [%{status: "passed", reusable: false}]} =
               Impact.run!(config, :test, [], opts)

      assert decision(config, :test, ".", opts).decision == :run
    end)
  end

  test "cache false artifact producers always execute and do not imply artifact caching" do
    workspace(fn root, config ->
      config = read_only_tasks(config, [:compile, :test, :docs, :dialyzer, :credo])
      config = put_task(config, :compile, args: ["compile"], cache?: false, preflight?: false)
      artifact = Path.join(root, "_build/materialized")

      mapper = fn command ->
        %{
          command
          | command: "sh",
            args: [
              "-c",
              "mkdir -p \"$1\"; touch \"$2\"",
              "produce",
              Path.dirname(artifact),
              artifact
            ]
        }
      end

      opts = [
        command_mapper: mapper,
        command_mapper_cache_key: "artifact fixture",
        runner_opts: @quiet
      ]

      for _ <- 1..2 do
        assert %{selected: 1, skipped: 0, executed_results: [%{reusable: false}]} =
                 Impact.run!(config, :compile, [], opts)

        assert File.regular?(artifact)
        File.rm!(artifact)
      end
    end)
  end

  test "formatter mutation causes downstream ready-state revalidation" do
    workspace(fn root, config ->
      config = put_task(config, :format, args: ["format"], preflight?: false)
      File.write!(Path.join(root, ".formatter.exs"), "[inputs: [\"lib/*.ex\"]]\n")
      File.write!(Path.join(root, "lib/sample.ex"), "defmodule Sample do\ndef value,do: 1\nend\n")
      seed!(config, [:test])
      assert decision(config, :test, ".").decision == :skip

      assert [%{selected: 1}, %{selected: 1, skipped: 0}] =
               Impact.run_many!(config, [:format, :test], runner_opts: @quiet)

      assert decision(config, :test, ".").decision == :skip
    end)
  end

  test "repeated task occurrences with distinct arguments retain separate outcomes" do
    workspace(fn _root, config ->
      config = read_only_tasks(config, [:compile, :test, :docs, :dialyzer, :credo])

      mapper = fn command ->
        %{command | command: "sh", args: ["-c", "true", Enum.join(command.args, " ")]}
      end

      opts = [
        command_mapper: mapper,
        command_mapper_cache_key: "occurrence fixture",
        runner_opts: @quiet
      ]

      assert [
               %{selected: 1, executed_results: [first]},
               %{selected: 1, executed_results: [second]}
             ] =
               Impact.run_many!(config, [{:test, ["one"]}, {:test, ["two"]}], opts)

      refute first.task_state_hash == second.task_state_hash

      assert [%{skipped: 1}, %{skipped: 1}] =
               Impact.run_many!(config, [{:test, ["one"]}, {:test, ["two"]}], opts)
    end)
  end

  test "only_projects excludes execution without excluding dependency inputs" do
    workspace(fn root, config ->
      create_project(root, "apps/leaf")
      create_project(root, "apps/consumer", ~s([{:leaf, path: "../leaf"}]))
      config = Keyword.put(config, :projects, ["apps/*"])
      opts = [only_projects: ["apps/consumer"]]
      before = decision(config, :compile, "apps/consumer", opts).task_state_hash
      File.write!(Path.join(root, "apps/leaf/lib/sample.ex"), "# new source\n")
      refute decision(config, :compile, "apps/consumer", opts).task_state_hash == before

      assert_raise ArgumentError, fn ->
        Impact.plan(config, :compile, [], only_projects: ["typo"])
      end
    end)
  end

  test "dry-run is provisional after a writer and never creates a store" do
    workspace(fn root, config ->
      config = put_task(config, :format, args: ["format"], preflight?: false)

      output =
        capture_io(fn ->
          assert [_, %{deferred: 1}] = Impact.run_many!(config, [:format, :test], dry_run: true)
        end)

      assert output =~ "provisional"
      assert output =~ "source="
      refute output =~ "baseline="
      refute File.exists?(Store.new(root).root)
    end)
  end

  test "run-wide overrides and unknown options fail before store mutation" do
    workspace(fn root, config ->
      for option <- [:runner_opts, :retention, :base, :changed_files, :store_dir, :impact_policy] do
        assert_raise ArgumentError, fn ->
          Impact.run_many!(config, [{:test, [], [{option, []}]}])
        end
      end

      assert_raise ArgumentError, fn -> Impact.run!(config, :test, [], forc: true) end

      assert_raise ArgumentError, ~r/removed in 0.6.0/, fn ->
        Impact.plan(config, :test, [], impact_policy: [deps_get_lockfile_self_invalidation: true])
      end

      assert_raise ArgumentError, ~r/unknown extra_config_inputs projects/, fn ->
        Impact.run!(config, :test, [], impact_policy: [extra_config_inputs: %{"missing" => []}])
      end

      assert_raise ArgumentError, ~r/extra_config_inputs must map/, fn ->
        Impact.run!(config, :test, [], impact_policy: [extra_config_inputs: %{"." => :all}])
      end

      refute File.exists?(Store.new(root).root)
    end)
  end

  test "known read-only opt-out invalidates its own task while preserving unrelated passes" do
    workspace(fn _root, config ->
      seed!(config, [:compile, :test])
      original_test = decision(config, :test, ".")
      opted = put_task(config, :compile, args: ["compile"], cache?: false, preflight?: false)
      Impact.run!(opted, :compile, [], runner_opts: @quiet)
      assert decision(config, :compile, ".").decision == :run
      assert decision(config, :test, ".").task_state_hash == original_test.task_state_hash
      assert decision(config, :test, ".").decision == :skip
    end)
  end
end

defmodule Blitz.TestState4Test do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.StateFixture
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestState.Store
  alias Blitz.TestSupport.CommandGate, as: Gate
  alias Blitz.TestSupport.RunnerFixture

  @quiet [announce?: false, emit_output?: false]

  test "an unkeyed environment callback disables reuse without becoming a writer" do
    workspace(fn root, config ->
      create_project(root, "apps/other")
      config = Keyword.put(config, :projects, [".", "apps/other"])
      seed!(config, [:compile, :test])

      callback =
        put_task(config, :compile, args: ["compile"], preflight?: false, env: fn _ -> [] end)

      assert %{kind: :validation, reusable?: false} =
               decision(callback, :compile, ".").classification

      Impact.run!(callback, :compile, [], only_projects: ["."], runner_opts: @quiet)
      assert decision(config, :test, "apps/other").decision == :skip
    end)
  end

  test "a scoped writer preserves unchanged external dependents but not changed inputs" do
    workspace(fn root, config ->
      create_project(root, "apps/leaf")
      create_project(root, "apps/parent", ~s([{:leaf, path: "../leaf"}]))
      config = Keyword.put(config, :projects, ["apps/leaf", "apps/parent"])
      seed!(config, [:compile])
      assert decision(config, :compile, "apps/parent").decision == :skip

      Impact.run!(config, :deps_get, [],
        only_projects: ["apps/leaf"],
        force: true,
        runner_opts: @quiet
      )

      assert decision(config, :compile, "apps/parent").decision == :skip
      File.write!(Path.join(root, "apps/leaf/lib/sample.ex"), "# actual source edit\n")
      assert decision(config, :compile, "apps/parent").decision == :run
    end)
  end

  test "read-only unkeyed callback runs without revoking unrelated validation" do
    workspace(fn root, config ->
      create_project(root, "apps/other")
      config = Keyword.put(config, :projects, [".", "apps/other"])
      seed!(config, [:compile, :test])

      callback =
        put_task(config, :compile,
          args: ["compile"],
          preflight?: false,
          read_only?: true,
          env: fn _ -> [] end
        )

      assert %{classification: %{kind: :validation, reusable?: false}} =
               decision(callback, :compile, ".")

      assert %{selected: 1, executed_results: [%{reusable: false}]} =
               Impact.run!(callback, :compile, [], only_projects: ["."], runner_opts: @quiet)

      assert decision(config, :test, "apps/other").decision == :skip
    end)
  end

  test "required output content and presence control producer reuse" do
    workspace(fn root, config ->
      config = read_only_tasks(config, [:compile, :test, :docs, :dialyzer, :credo])

      config =
        put_task(config, :compile,
          args: ["compile"],
          preflight?: false,
          read_only?: true,
          required_outputs: ["_build/materialized"]
        )

      artifact = Path.join(root, "_build/materialized")
      marker = Path.join(root, "_build/remove_output")

      mapper = fn command ->
        %{
          command
          | command: "sh",
            args: [
              "-c",
              "mkdir -p _build; if test -e _build/remove_output; then rm -f _build/materialized; else printf output > _build/materialized; fi"
            ]
        }
      end

      opts = [
        command_mapper: mapper,
        command_mapper_cache_key: "output-contract",
        runner_opts: @quiet
      ]

      assert %{selected: 1, executed_results: [%{reusable: true}]} =
               Impact.run!(config, :compile, [], opts)

      assert %{selected: 0, skipped: 1} = Impact.run!(config, :compile, [], opts)
      File.write!(artifact, "wrong")
      assert %{selected: 1} = Impact.run!(config, :compile, [], opts)
      File.rm!(artifact)
      assert %{selected: 1} = Impact.run!(config, :compile, [], opts)
      assert File.read!(artifact) == "output"

      File.write!(marker, "")

      error =
        assert_raise Blitz.Error, ~r/required outputs are missing/, fn ->
          Impact.run!(config, :compile, [], Keyword.put(opts, :force, true))
        end

      assert [%{exit_code: 0}] = error.failures
      File.rm!(marker)
      File.write!(artifact, "output")
      assert %{selected: 1} = Impact.run!(config, :compile, [], opts)
      assert %{selected: 0, skipped: 1} = Impact.run!(config, :compile, [], opts)
    end)
  end

  test "inline inspection respects explicit memory ceilings and preserves evidence" do
    for memory <- [416, 512] do
      workspace(fn _root, config ->
        config =
          put_task(config, :test,
            args: ["test"],
            mix_env: "test",
            preflight?: false,
            read_only?: true,
            resources: %{cpu: 1, memory_mib: 384}
          )

        parent = self()

        sink = fn
          :admitted, fields ->
            send(parent, {:inline_admitted, memory, fields})

          _event, _fields ->
            :ok
        end

        opts = [
          runner_opts: @quiet ++ [budget: [cpu: 1, memory_mib: memory]]
        ]

        internal = [
          event_sink: sink,
          provider: RunnerFixture.provider(1000, 4096)
        ]

        assert [%{selected: 1, executed_results: [%{reusable: true}]}] =
                 Impact.run_many_internal!(config, [:test], opts, internal)

        if memory == 416 do
          assert_received {:inline_admitted, ^memory,
                           %{kind: :local, id: "mix-inspection", memory_mib: 384}}

          refute_received {:inline_admitted, ^memory, %{memory_mib: 448}}
        else
          assert_received {:inline_admitted, ^memory, %{kind: :local, memory_mib: 448}}

          refute_received {:inline_admitted, ^memory, %{id: "mix-inspection"}}
        end

        assert [%{selected: 0, skipped: 1}] =
                 Impact.run_many_internal!(config, [:test], opts, internal)
      end)
    end
  end

  test "live warm and source-only runs reuse configuration but not stale validation" do
    workspace(fn root, config ->
      File.write!(Path.join(root, "test/sample_test.exs"), """
      defmodule SampleTest do
        use ExUnit.Case, async: true
        test "real validation", do: assert(Sample.value() == 1)
      end
      """)

      parent = self()

      sink = fn
        :impact_metrics, fields -> send(parent, {:observed, fields})
        _name, _fields -> :ok
      end

      opts = [runner_opts: @quiet]
      run = fn -> Impact.run_many_internal!(config, [:test], opts, event_sink: sink) end
      assert [%{selected: 1}] = run.()
      assert_received {:observed, %{inspector_subprocesses: cold}}
      assert cold > 0
      assert [%{selected: 0, skipped: 1}] = run.()
      assert_received {:observed, %{inspector_subprocesses: 0}}

      inspection_dir = Store.inspection_dir(Store.new(root))
      [record] = Path.wildcard(Path.join(inspection_dir, "*.json"))
      assert Bitwise.band(File.stat!(record).mode, 0o777) == 0o600

      File.rm!(record)
      assert [%{selected: 0, skipped: 1}] = run.()
      assert_received {:observed, %{inspector_subprocesses: after_removal}}
      assert after_removal > 0

      File.write!(record, "{malformed")
      assert [%{selected: 0, skipped: 1}] = run.()
      assert_received {:observed, %{inspector_subprocesses: after_corruption}}
      assert after_corruption > 0

      File.write!(
        Path.join(root, "lib/sample.ex"),
        "defmodule Sample do\n  def value, do: 1\nend\n# edited\n"
      )

      assert [%{selected: 1}] = run.()
      assert_received {:observed, %{inspector_subprocesses: 0}}

      File.write!(
        Path.join(root, "mix.exs"),
        File.read!(Path.join(root, "mix.exs")) <> "\n# config edit\n"
      )

      assert [%{selected: 1}] = run.()
      assert_received {:observed, %{inspector_subprocesses: changed}}
      assert changed > 0

      File.write!(
        Path.join(root, "lib/sample.ex"),
        "defmodule Sample do\n  def value, do: 2\nend\n"
      )

      error = assert_raise Blitz.Error, fn -> run.() end
      assert [%{exit_code: code, failure_kind: :exit}] = error.failures
      assert is_integer(code) and code != 0
      assert_received {:observed, %{inspector_subprocesses: 0}}
    end)
  end

  @tag skip: not Blitz.ProcessExecution.supported?()
  test "workspace owner death settles a live inspector and its private protocol" do
    workspace(fn root, config ->
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, packet: 4, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      project = Path.join(root, "mix.exs")

      File.write!(
        project,
        """
        {:ok, gate} = :gen_tcp.connect({127, 0, 0, 1}, #{port}, [:binary, active: false, packet: 4])
        :ok = :gen_tcp.send(gate, :erlang.term_to_binary({System.pid(), :init.get_plain_arguments()}))
        {:ok, "continue"} = :gen_tcp.recv(gate, 0)
        """ <> File.read!(project)
      )

      parent = self()

      sink = fn
        :run_started, %{scheduler: scheduler} -> send(parent, {:workspace_scheduler, scheduler})
        _event, _fields -> :ok
      end

      {owner, owner_ref} =
        spawn_monitor(fn ->
          Impact.run_many_internal!(
            config,
            [:test],
            [runner_opts: @quiet],
            event_sink: sink,
            provider: RunnerFixture.provider()
          )
        end)

      try do
        assert_receive {:workspace_scheduler, scheduler}, 30_000
        scheduler_ref = Process.monitor(scheduler)
        assert {:ok, gate} = :gen_tcp.accept(listener, 10_000)
        assert {:ok, receipt} = :gen_tcp.recv(gate, 0, 10_000)
        {pid, argv} = :erlang.binary_to_term(receipt, [:safe])

        [response] =
          Enum.filter(Enum.map(argv, &List.to_string/1), &String.ends_with?(&1, "/response.json"))

        directory = Path.dirname(response)
        assert File.regular?(response <> ".request")
        assert {_, 0} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)

        Process.exit(owner, :kill)
        assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, 30_000
        assert_receive {:DOWN, ^scheduler_ref, :process, ^scheduler, :normal}, 30_000
        assert {:error, :closed} = :gen_tcp.recv(gate, 0, 1_000)
        assert {_, 1} = System.cmd("kill", ["-0", pid], stderr_to_stdout: true)
        refute File.exists?(directory)

        store = Store.new(root)
        assert File.regular?(Path.join(store.root, ".owner/owner.json"))
        assert Path.wildcard(Path.join(store.root, "workspaces/**/*.json")) == []
      after
        if Process.alive?(owner), do: Process.exit(owner, :kill)
        :gen_tcp.close(listener)
      end
    end)
  end

  @tag skip: not Blitz.ProcessExecution.supported?()
  test "an independent validation completes while an earlier reader inspects" do
    workspace(fn root, config ->
      create_project(root, "apps/alpha")

      config =
        config
        |> put_task(:test,
          args: ["test"],
          mix_env: "test",
          preflight?: false,
          read_only?: true,
          resources: %{cpu: 1, memory_mib: 384}
        )
        |> Keyword.put(:projects, [".", "apps/alpha"])

      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      project = Path.join(root, "mix.exs")

      File.write!(
        project,
        """
        if Enum.any?(:init.get_plain_arguments(), &String.ends_with?(List.to_string(&1), "/response.json")) do
          {:ok, gate} = :gen_tcp.connect({127, 0, 0, 1}, #{port}, [:binary, active: false])
          {:ok, "go"} = :gen_tcp.recv(gate, 2)
          :ok = :gen_tcp.close(gate)
        end
        """ <> File.read!(project)
      )

      parent = self()

      sink = fn
        :completed, %{id: "apps/alpha", failure_kind: nil} ->
          send(parent, :alpha_executed)

        :impact_metrics, fields ->
          send(parent, {:inspection_metrics, fields})

        _event, _fields ->
          :ok
      end

      owner =
        Task.async(fn ->
          Impact.run_many_internal!(
            config,
            [:test],
            [runner_opts: @quiet],
            event_sink: sink,
            provider: RunnerFixture.provider(2000, 4096)
          )
        end)

      try do
        assert {:ok, gate} = :gen_tcp.accept(listener, 10_000)
        assert_receive :alpha_executed, 6_000
        :ok = :gen_tcp.send(gate, "go")
        :ok = :gen_tcp.close(gate)
        assert [%{selected: 2, skipped: 0}] = Task.await(owner, 30_000)
        assert_received {:inspection_metrics, %{inspector_subprocesses: 2}}
      after
        Task.shutdown(owner, :brutal_kill)
        :gen_tcp.close(listener)
      end
    end)
  end

  @tag skip: not Blitz.ProcessExecution.supported?()
  test "owner cancellation during terminal verification leaves the forced attempt pending" do
    workspace(fn root, config ->
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      project = Path.join(root, "mix.exs")

      File.write!(
        project,
        """
        if File.exists?("_build/gate_terminal") do
          {:ok, gate} = :gen_tcp.connect({127, 0, 0, 1}, #{port}, [:binary, active: false])
          {:ok, "go"} = :gen_tcp.recv(gate, 2)
        end
        """ <> File.read!(project)
      )

      config = read_only_tasks(config, [:test])

      mapper = fn command ->
        %{
          command
          | command: "sh",
            args: [
              "-c",
              "if test -f _build/trigger_terminal; then printf '\\n# changed\\n' >> mix.exs && touch _build/gate_terminal; fi"
            ]
        }
      end

      opts = [
        command_mapper: mapper,
        command_mapper_cache_key: "terminal cancellation",
        runner_opts: @quiet
      ]

      provider = RunnerFixture.provider()

      assert [%{selected: 1, executed_results: [%{reusable: true}]}] =
               Impact.run_many_internal!(config, [:test], opts, provider: provider)

      store = Store.new(root)
      [record] = Path.wildcard(Path.join(store.root, "workspaces/*/records/**/*.json"))
      assert %{"status" => "passed"} = record |> File.read!() |> JSON.decode!()
      File.mkdir_p!(Path.join(root, "_build"))
      File.touch!(Path.join(root, "_build/trigger_terminal"))
      parent = self()

      sink = fn
        :run_started, %{scheduler: scheduler} -> send(parent, {:workspace_scheduler, scheduler})
        :completed, %{id: ".", failure_kind: nil} -> send(parent, :validation_completed)
        _event, _fields -> :ok
      end

      {owner, owner_ref} =
        spawn_monitor(fn ->
          Impact.run_many_internal!(config, [:test], Keyword.put(opts, :force, true),
            event_sink: sink,
            provider: provider
          )
        end)

      try do
        assert_receive {:workspace_scheduler, scheduler}, 30_000
        scheduler_ref = Process.monitor(scheduler)
        assert_receive :validation_completed, 10_000
        assert {:ok, gate} = :gen_tcp.accept(listener, 10_000)
        assert %{"status" => "pending"} = record |> File.read!() |> JSON.decode!()

        Process.exit(owner, :kill)
        assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, 30_000
        assert_receive {:DOWN, ^scheduler_ref, :process, ^scheduler, :normal}, 30_000
        assert {:error, :closed} = :gen_tcp.recv(gate, 0, 1_000)
        assert %{"status" => "pending"} = record |> File.read!() |> JSON.decode!()
      after
        if Process.alive?(owner), do: Process.exit(owner, :kill)
        :gen_tcp.close(listener)
      end
    end)
  end

  @tag skip: not Blitz.ProcessExecution.supported?()
  test "aggregate readers share matching inspections on one and two child budgets" do
    for slots <- [1, 2] do
      workspace(fn root, config ->
        projects = ["apps/alpha", "apps/bravo"]

        {:ok, listener} =
          :gen_tcp.listen(0, [:binary, active: false, packet: 4, ip: {127, 0, 0, 1}])

        {:ok, port} = :inet.port(listener)

        Enum.each(projects, fn id ->
          create_project(root, id)
          path = Path.join([root, id, "mix.exs"])

          File.write!(
            path,
            """
            {:ok, gate} = :gen_tcp.connect({127, 0, 0, 1}, #{port}, [:binary, active: false, packet: 4])
            :ok = :gen_tcp.send(gate, #{inspect(id)})
            {:ok, "go"} = :gen_tcp.recv(gate, 0)
            :ok = :gen_tcp.close(gate)
            """ <> File.read!(path)
          )
        end)

        config =
          config
          |> read_only_tasks([:docs])
          |> Keyword.put(:projects, projects)

        parent = self()

        sink = fn
          :impact_metrics, fields -> send(parent, {:inspection_metrics, fields})
          :run_finished, fields -> send(parent, {:inspection_budget, fields.max_weight})
          _event, _fields -> :ok
        end

        opts = [
          command_mapper: &noop/1,
          command_mapper_cache_key: "aggregate docs inspection",
          impact_policy: [aggregate_docs_projects: projects],
          runner_opts: @quiet
        ]

        owner =
          Task.async(fn ->
            Impact.run_many_internal!(config, [:docs], opts,
              event_sink: sink,
              provider: RunnerFixture.provider(slots * 1000)
            )
          end)

        try do
          started =
            1..2
            |> Enum.chunk_every(slots)
            |> Enum.flat_map(fn batch ->
              children =
                Enum.map(batch, fn _ ->
                  assert {:ok, gate} = :gen_tcp.accept(listener, 10_000)
                  assert {:ok, id} = :gen_tcp.recv(gate, 0, 10_000)
                  {id, gate}
                end)

              Enum.map(children, fn {id, gate} ->
                :ok = :gen_tcp.send(gate, "go")
                :ok = :gen_tcp.close(gate)
                id
              end)
            end)

          assert Enum.sort(started) == projects
          assert [%{selected: 2, skipped: 0}] = Task.await(owner, 30_000)
          assert_received {:inspection_metrics, %{inspector_subprocesses: 2}}
          assert_received {:inspection_budget, max_weight}
          assert max_weight <= slots * 1000
        after
          Task.shutdown(owner, :brutal_kill)
          :gen_tcp.close(listener)
        end
      end)
    end
  end

  @tag :scheduler_regression
  test "ordinary read-only same-id pipelines overlap independent projects" do
    workspace(fn root, config ->
      config = read_only_tasks(config, [:compile, :test, :docs, :dialyzer, :credo])
      create_project(root, "apps/alpha")
      config = Keyword.put(config, :projects, [".", "apps/alpha"])

      mapper = fn command ->
        label = hd(command.args) <> "_" <> command.id
        fixture = Gate.command(command.id, label)
        %{command | command: fixture.command, args: fixture.args}
      end

      Gate.with_gate(fn gate ->
        task =
          Gate.run(gate, fn ->
            Impact.run_many_internal!(
              config,
              [:compile, :test],
              [
                command_mapper: mapper,
                command_mapper_cache_key: "gate read-only validation",
                runner_opts: [budget: [cpu: 2]]
              ],
              provider: RunnerFixture.provider()
            )
          end)

        %{"compile_." => root_gate, "compile_apps/alpha" => alpha} =
          Gate.starts(gate, ["compile_.", "compile_apps/alpha"])

        Gate.release(alpha)
        Gate.completion(gate, "apps/alpha")
        %{"test_apps/alpha" => alpha_test} = Gate.starts(gate, ["test_apps/alpha"])
        Gate.release(alpha_test)
        Gate.completion(gate, "apps/alpha")
        Gate.release(root_gate)
        Gate.completion(gate, ".")
        %{"test_." => root_test} = Gate.starts(gate, ["test_."])
        Gate.release(root_test)
        assert [%{selected: 2}, %{selected: 2}] = Gate.await(task)
      end)
    end)
  end
end

defmodule Blitz.TestStateSelectionMatrixTest do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.StateFixture

  test "dirty documentation preserves exact non-doc task states" do
    workspace(fn root, config ->
      create_project(root, "apps/demo")
      config = Keyword.put(config, :projects, [".", "apps/*"])
      internal = policy_fixture(root, %{"." => [], "apps/demo" => []})
      seed!(config, [:deps_get, :format, :compile, :test, :credo, :dialyzer, :docs], internal)
      File.write!(Path.join(root, "apps/demo/README.md"), "# changed\n")

      for task <- [:deps_get, :format, :compile, :test, :credo, :dialyzer] do
        assert decision(config, task, "apps/demo", [], internal).decision == :skip
      end

      assert planned_decisions(config, :docs, internal) == %{"apps/demo" => :run, "." => :skip}
    end)
  end

  test "test-only edits affect owner format test and credo while compile remains exact" do
    workspace(fn root, config ->
      internal = policy_fixture(root, %{"." => []})
      seed!(config, [:deps_get, :format, :compile, :test, :credo, :dialyzer, :docs], internal)
      File.write!(Path.join(root, "test/sample_test.exs"), "# test input change\n")

      for task <- [:format, :test, :credo],
          do: assert(decision(config, task, ".", [], internal).decision == :run)

      for task <- [:deps_get, :compile, :dialyzer, :docs],
          do: assert(decision(config, task, ".", [], internal).decision == :skip)
    end)
  end

  # The full task matrix uses real files/store/decisions and a declared graph.
  test "source changes propagate through two-hop paths but acquisition ignores source-only edits" do
    workspace(fn root, config ->
      create_project(root, "apps/c")
      create_project(root, "apps/b", ~s([{:c, path: "../c"}]))
      create_project(root, "apps/a", ~s([{:b, path: "../b"}]))
      create_project(root, "apps/unrelated")
      config = Keyword.put(config, :projects, ["apps/*"])

      internal =
        policy_fixture(root, %{
          "apps/a" => ["apps/b"],
          "apps/b" => ["apps/c"],
          "apps/c" => [],
          "apps/unrelated" => []
        })

      seed!(config, [:deps_get, :format, :compile, :test, :credo, :dialyzer, :docs], internal)

      File.write!(
        Path.join(root, "apps/c/lib/sample.ex"),
        "defmodule C do\n  def value, do: 2\nend\n"
      )

      for task <- [:format, :compile, :test, :credo, :dialyzer, :docs] do
        assert planned_decisions(config, task, internal) == %{
                 "apps/a" => :run,
                 "apps/b" => :run,
                 "apps/c" => :run,
                 "apps/unrelated" => :skip
               }
      end

      assert planned_decisions(config, :deps_get, internal) == %{
               "apps/a" => :skip,
               "apps/b" => :skip,
               "apps/c" => :skip,
               "apps/unrelated" => :skip
             }
    end)
  end

  test "upstream lock and mix declarations change dependency-sensitive and acquisition keys" do
    workspace(fn root, config ->
      create_project(root, "apps/leaf")
      create_project(root, "apps/parent", ~s([{:leaf, path: "../leaf"}]))
      config = Keyword.put(config, :projects, ["apps/*"])

      internal = policy_fixture(root, %{"apps/parent" => ["apps/leaf"], "apps/leaf" => []})

      before =
        for task <- [:deps_get, :compile, :test, :credo, :docs],
            into: %{},
            do: {task, decision(config, task, "apps/parent", [], internal).task_state_hash}

      File.write!(Path.join(root, "apps/leaf/mix.lock"), "%{}\n\n")

      for {task, hash} <- before do
        assert is_binary(hash)
        refute decision(config, task, "apps/parent", [], internal).task_state_hash == hash
      end

      seed!(config, [:compile], internal)
      File.write!(Path.join(root, "apps/leaf/mix.exs"), project_source("leaf", "[]", "0.1.1"))
      assert decision(config, :compile, "apps/parent", [], internal).decision == :run
    end)
  end
end
