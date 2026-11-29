defmodule Blitz.TestSupport.StateFixture do
  import ExUnit.Assertions
  alias Blitz.Command
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestState.Store

  def planned_decisions(config, task) do
    Impact.plan(config, task).stages
    |> Enum.flat_map(& &1.decisions)
    |> Enum.filter(&(&1.task == task and &1.occurrence?))
    |> Map.new(&{&1.command.id, &1.decision})
  end

  def decision(config, task, project, opts \\ []) do
    Impact.plan(config, task, [], opts).stages
    |> Enum.flat_map(& &1.decisions)
    |> Enum.find(&(&1.task == task and &1.command.id == project and &1.occurrence?))
  end

  def seed!(config, tasks) do
    decisions =
      Enum.flat_map(tasks, fn task ->
        Impact.plan(config, task).stages
        |> Enum.flat_map(& &1.decisions)
        |> Enum.filter(& &1.occurrence?)
      end)

    Store.with_lease(Store.new(config[:root]), fn store ->
      Enum.each(decisions, fn item ->
        assert is_binary(item.task_state_hash), inspect(item)

        Store.record!(
          store,
          Map.merge(Impact.expected_identity(item), %{
            status: "passed",
            reusable: true,
            exit_code: 0,
            duration_ms: 0,
            output_tail: []
          })
        )
      end)
    end)
  end

  def noop(%Command{} = command), do: %{command | command: "sh", args: ["-c", "true"]}

  def flush_mapped do
    receive do
      {:mapped, _} -> flush_mapped()
    after
      0 -> :ok
    end
  end

  def workspace(fun) do
    root = Path.join(System.tmp_dir!(), "blitz_state_v2_#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    create_project(root, ".")

    config = [
      root: root,
      projects: ["."],
      tasks: [
        deps_get: [args: ["deps.get"], preflight?: false],
        format: [args: ["format", "--check-formatted"], preflight?: false],
        compile: [args: ["compile"], preflight?: false],
        test: [args: ["test"], mix_env: "test", preflight?: false],
        credo: [args: ["credo"], preflight?: false],
        dialyzer: [args: ["dialyzer"], preflight?: false],
        docs: [args: ["docs"], preflight?: false]
      ]
    ]

    try do
      fun.(root, config)
    after
      File.rm_rf!(root)
    end
  end

  def put_task(config, task, value),
    do: Keyword.update!(config, :tasks, &Keyword.put(&1, task, value))

  def create_project(root, relative, deps \\ "[]") do
    path = Path.expand(relative, root)
    name = if relative == ".", do: "sample", else: Path.basename(relative)
    File.mkdir_p!(Path.join(path, "lib"))
    File.mkdir_p!(Path.join(path, "test"))
    File.write!(Path.join(path, "mix.exs"), project_source(name, deps, "0.1.0"))
    File.write!(Path.join(path, "mix.lock"), "%{}\n")

    File.write!(
      Path.join(path, "lib/sample.ex"),
      "defmodule #{Macro.camelize(name)} do\n  def value, do: 1\nend\n"
    )

    File.write!(Path.join(path, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(
      Path.join(path, "test/sample_test.exs"),
      "defmodule #{Macro.camelize(name)}Test do\n  use ExUnit.Case\n  test \"ok\", do: assert(true)\nend\n"
    )

    File.write!(Path.join(path, "README.md"), "# #{name}\n")
  end

  def project_source(name, deps, version) do
    """
    defmodule #{Macro.camelize(name)}.MixProject do
      use Mix.Project
      def project, do: [app: :#{name}, version: "#{version}", elixir: "~> 1.18", deps: #{deps}]
    end
    """
  end

  def init_git(root) do
    for args <- [
          ["init"],
          ["config", "user.email", "test@example.com"],
          ["config", "user.name", "Blitz Test"],
          ["add", "."],
          ["commit", "-m", "fixture"]
        ] do
      {output, code} = System.cmd("git", ["-C", root | args], stderr_to_stdout: true)
      assert code == 0, output
    end
  end
end

defmodule Blitz.TestStateTest do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.StateFixture
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestState.Git
  alias Blitz.TestState.Store

  @quiet [announce?: false, emit_output?: false]

  test "warm execution re-evaluates the mapper and returns one summary per specification" do
    workspace(fn root, config ->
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

      assert [%{selected: 1}, %{selected: 1}] = Impact.run_many!(config, [:compile, :test], opts)
      assert_received {:mapped, "."}
      flush_mapped()

      assert [
               %{selected: 0, skipped: 1, total: 1, executed_results: []},
               %{selected: 0, skipped: 1, total: 1, executed_results: []}
             ] =
               Impact.run_many!(config, [:compile, :test], opts)

      assert_received {:mapped, "."}
      refute File.exists?(Path.join(Store.new(root).root, "baselines"))
      refute File.exists?(Path.join(Store.new(root).root, "manifests"))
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

  test "changing explicit mapper key changes identity" do
    workspace(fn _root, config ->
      opts = [command_mapper: &noop/1, command_mapper_cache_key: "v1"]
      before = decision(config, :compile, ".", opts)

      after_key =
        decision(config, :compile, ".", Keyword.put(opts, :command_mapper_cache_key, "v2"))

      assert is_binary(before.task_state_hash)
      refute before.task_state_hash == after_key.task_state_hash
    end)
  end

  test "only the exact current index authorizes a skip; missing and corrupt indexes run" do
    workspace(fn root, config ->
      seed!(config, [:compile])
      state = decision(config, :compile, ".")
      assert state.decision == :skip, inspect(state)
      assert state.coverage_source == :exact_task_state
      refute Map.has_key?(state, :baseline_available?)
      path = Store.index_path(Store.new(root), state.task_state_hash)
      File.rm!(path)
      assert decision(config, :compile, ".").decision == :run
      File.write!(path, ~s({"status":"passed","output":"fake hash"))
      assert decision(config, :compile, ".").decision == :run
    end)
  end

  test "dirty documentation preserves exact non-doc task states" do
    workspace(fn root, config ->
      create_project(root, "apps/demo")
      config = Keyword.put(config, :projects, [".", "apps/*"])
      seed!(config, [:deps_get, :format, :compile, :test, :credo, :dialyzer, :docs])
      File.write!(Path.join(root, "apps/demo/README.md"), "# changed\n")

      for task <- [:deps_get, :format, :compile, :test, :credo, :dialyzer] do
        assert decision(config, task, "apps/demo").decision == :skip
      end

      assert decision(config, :docs, "apps/demo").decision == :run
      assert decision(config, :docs, ".").decision == :skip
    end)
  end

  test "test-only edits affect owner format test and credo while compile remains exact" do
    workspace(fn root, config ->
      seed!(config, [:deps_get, :format, :compile, :test, :credo, :dialyzer, :docs])
      File.write!(Path.join(root, "test/sample_test.exs"), "# test input change\n")

      for task <- [:format, :test, :credo],
          do: assert(decision(config, task, ".").decision == :run)

      for task <- [:deps_get, :compile, :dialyzer, :docs],
          do: assert(decision(config, task, ".").decision == :skip)
    end)
  end

  # This integration uses multiple complete plans across four real Mix projects.
  @tag timeout: 120_000
  test "source changes propagate through two-hop paths but acquisition ignores source-only edits" do
    workspace(fn root, config ->
      create_project(root, "apps/c")
      create_project(root, "apps/b", ~s([{:c, path: "../c"}]))
      create_project(root, "apps/a", ~s([{:b, path: "../b"}]))
      create_project(root, "apps/unrelated")
      config = Keyword.put(config, :projects, ["apps/*"])
      seed!(config, [:deps_get, :format, :compile, :test, :credo, :dialyzer, :docs])

      File.write!(
        Path.join(root, "apps/c/lib/sample.ex"),
        "defmodule C do\n  def value, do: 2\nend\n"
      )

      for task <- [:format, :compile, :test, :credo, :dialyzer, :docs] do
        assert planned_decisions(config, task) == %{
                 "apps/a" => :run,
                 "apps/b" => :run,
                 "apps/c" => :run,
                 "apps/unrelated" => :skip
               }
      end

      assert planned_decisions(config, :deps_get) == %{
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

      before =
        for task <- [:deps_get, :compile, :test, :credo, :docs],
            into: %{},
            do: {task, decision(config, task, "apps/parent").task_state_hash}

      File.write!(Path.join(root, "apps/leaf/mix.lock"), "%{}\n\n")

      for {task, hash} <- before do
        assert is_binary(hash)
        refute decision(config, task, "apps/parent").task_state_hash == hash
      end

      seed!(config, [:compile])
      File.write!(Path.join(root, "apps/leaf/mix.exs"), project_source("leaf", "[]", "0.1.1"))
      assert decision(config, :compile, "apps/parent").decision == :run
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

  @quiet [announce?: false, emit_output?: false]
  @capacity Blitz.Resources.detect() |> Map.take([:cpu, :cpu_millicpus, :memory_mib])

  test "an opaque unkeyed environment callback cannot preserve unrelated evidence" do
    workspace(fn root, config ->
      create_project(root, "apps/other")
      config = Keyword.put(config, :projects, [".", "apps/other"])
      seed!(config, [:compile, :test])

      callback =
        put_task(config, :compile, args: ["compile"], preflight?: false, env: fn _ -> [] end)

      assert decision(callback, :compile, ".").classification.kind == :opaque_writer
      Impact.run!(callback, :compile, [], only_projects: ["."], runner_opts: @quiet)
      assert decision(config, :test, "apps/other").decision == :run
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
      config =
        put_task(config, :compile,
          args: ["compile"],
          preflight?: false,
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

  test "live warm and source-only runs reuse configuration but not stale validation" do
    workspace(fn root, config ->
      parent = self()

      sink = fn
        :impact_metrics, fields -> send(parent, {:observed, fields})
        _name, _fields -> :ok
      end

      opts = [impact_policy: [inspection_inputs: []], runner_opts: @quiet]
      run = fn -> Impact.run_many_internal!(config, [:test], opts, event_sink: sink) end
      assert [%{selected: 1}] = run.()
      assert_receive {:observed, %{inspector_subprocesses: cold}}
      assert cold > 0
      assert [%{selected: 0, skipped: 1}] = run.()
      assert_receive {:observed, %{inspector_subprocesses: 0}}

      inspection_dir = Path.join(Store.new(root).root, "inspection")
      [record] = Path.wildcard(Path.join(inspection_dir, "*.json"))
      assert Bitwise.band(File.stat!(record).mode, 0o777) == 0o600

      File.rm!(record)
      assert [%{selected: 0, skipped: 1}] = run.()
      assert_receive {:observed, %{inspector_subprocesses: after_removal}}
      assert after_removal > 0

      File.write!(record, "{malformed")
      assert [%{selected: 0, skipped: 1}] = run.()
      assert_receive {:observed, %{inspector_subprocesses: after_corruption}}
      assert after_corruption > 0

      File.write!(Path.join(root, "lib/sample.ex"), "defmodule Sample do\nend\n# edited\n")
      assert [%{selected: 1}] = run.()
      assert_receive {:observed, %{inspector_subprocesses: 0}}

      File.write!(
        Path.join(root, "mix.exs"),
        File.read!(Path.join(root, "mix.exs")) <> "\n# config edit\n"
      )

      assert [%{selected: 1}] = run.()
      assert_receive {:observed, %{inspector_subprocesses: changed}}
      assert changed > 0
    end)
  end

  @tag :scheduler_regression
  @tag skip: @capacity.cpu < 2 or is_nil(@capacity.memory_mib) or @capacity.memory_mib < 768
  test "ordinary read-only same-id pipelines overlap independent projects" do
    workspace(fn root, config ->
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
            Impact.run_many!(config, [:compile, :test],
              command_mapper: mapper,
              command_mapper_cache_key: "gate read-only validation",
              runner_opts: [budget: [cpu: 2]]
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
