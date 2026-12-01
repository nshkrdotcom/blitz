defmodule Blitz.ImpactTest do
  use ExUnit.Case, async: true

  alias Blitz.{Error, MixWorkspace}
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestState.Store

  @runner [announce?: false, emit_output?: false, budget: [cpu: 1]]

  setup do
    base =
      Path.join(
        System.tmp_dir!(),
        "blitz-impact-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    File.mkdir!(base)

    root = Path.join(base, "workspace")
    for path <- ["a", "b", "../external", "../leaf"], do: project(root, path)
    on_exit(fn -> File.rm_rf!(base) end)
    {:ok, root: root}
  end

  defp project(root, path) do
    dir = Path.expand(path, root)
    File.mkdir_p!(Path.join(dir, "lib"))

    dependencies =
      case path do
        "a" -> ~s|[{:external, path: "../../external"}]|
        "../external" -> ~s|[{:leaf, path: "../leaf"}]|
        _ -> "[]"
      end

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule Fixture.#{Macro.camelize(Path.basename(path))}.MixProject do
      use Mix.Project
      def project, do: [app: :#{Path.basename(path)}, version: "0.1.0", deps: #{dependencies}]
    end
    """)

    File.write!(Path.join(dir, "lib/input.ex"), "# input\n")
  end

  defp config(root, overrides \\ []) do
    Keyword.merge(
      [
        root: root,
        projects: ["a", "b"],
        tasks: [
          check: [
            args: ["test"],
            read_only?: true,
            resources: [cpu: 1, memory_mib: 32]
          ],
          another: [
            args: ["format", "--check-formatted"],
            read_only?: true,
            resources: [cpu: 1, memory_mib: 32]
          ]
        ]
      ],
      overrides
    )
  end

  defp mapper(script) do
    fn command ->
      %{command | command: "sh", args: ["-c", script, "blitz" | command.args]}
    end
  end

  defp opts(script \\ "printf 'checked\\n'", overrides \\ []) do
    Keyword.merge(
      [runner: @runner, command_mapper: mapper(script)],
      overrides
    )
  end

  test "cold execution, exact skip, and transitive external invalidation", %{root: root} do
    workspace = config(root)
    first = Impact.run!(workspace, :check, [], opts())
    assert Enum.map(first.executed_results, & &1.project_path) == ["a", "b"]
    assert first.skipped == 0
    warm = Impact.run!(workspace, :check, [], opts())
    assert warm.executed_results == []
    assert warm.skipped == 2

    File.write!(Path.expand("../leaf/lib/input.ex", root), "# changed\n")
    dirty = Impact.run!(workspace, :check, [], opts())
    assert Enum.map(dirty.executed_results, & &1.project_path) == ["a"]
    assert dirty.skipped == 1
  end

  test "warm skips do not require command resources, a rejected reservation leaves evidence intact",
       %{
         root: root
       } do
    workspace = config(root)
    options = opts("true", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results

    constrained =
      Keyword.put(options, :runner,
        announce?: false,
        emit_output?: false,
        budget: [cpu: 1, memory_mib: 1]
      )

    assert 1 = Impact.run!(workspace, :check, [], constrained).skipped

    assert_raise Error, fn ->
      Impact.run!(workspace, :check, [], Keyword.put(constrained, :force, true))
    end

    assert 1 = Impact.run!(workspace, :check, [], options).skipped
  end

  test "unknown graph nodes never yield reusable evidence", %{root: root} do
    workspace = config(root)
    File.rm!(Path.expand("../leaf/mix.exs", root))

    for _ <- 1..2 do
      result = Impact.run!(workspace, :check, [], opts("true", only_projects: ["a"]))
      assert [_] = result.executed_results
      assert result.skipped == 0
    end
  end

  test "argv, effective env, lock content and declared evidence key are evidence inputs", %{
    root: root
  } do
    workspace = config(root)
    options = opts("true", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, ["one"], options).executed_results
    assert 1 = Impact.run!(workspace, :check, ["one"], options).skipped
    assert [_] = Impact.run!(workspace, :check, ["two"], options).executed_results
    File.mkdir_p!(Path.join(root, "a/deps"))
    File.write!(Path.join(root, "a/mix.lock"), "%{}\n")
    assert [_] = Impact.run!(workspace, :check, ["two"], options).executed_results

    changed =
      Keyword.put(options, :command_mapper, fn command ->
        mapped = mapper("true").(command)
        %{mapped | env: [{"FIXTURE_INPUT", "changed"} | mapped.env]}
      end)

    assert [_] = Impact.run!(workspace, :check, ["two"], changed).executed_results

    changed_workspace =
      Keyword.update!(workspace, :tasks, fn tasks ->
        Keyword.update!(tasks, :check, &Keyword.put(&1, :evidence, "other"))
      end)

    assert [_] = Impact.run!(changed_workspace, :check, ["two"], changed).executed_results
  end

  test "declared materialized content invalidates even with an unchanged lock", %{root: root} do
    checkout = Path.join(root, "a/deps/demo")
    File.mkdir_p!(checkout)
    File.write!(Path.join(checkout, "mix.exs"), "# checkout")
    File.mkdir_p!(Path.join(root, "a/deps"))
    File.write!(Path.join(root, "a/mix.lock"), "%{}\n")

    workspace =
      config(root,
        tasks: [
          check: [
            args: ["test"],
            read_only?: true,
            requires: ["deps/demo/mix.exs"],
            inputs: ["deps/demo"],
            resources: [cpu: 1, memory_mib: 32]
          ]
        ]
      )

    options = opts("true", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    assert 1 = Impact.run!(workspace, :check, [], options).skipped
    File.write!(Path.join(checkout, "new.ex"), "# changed checkout")
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    File.rm!(Path.join(checkout, "mix.exs"))

    assert_raise Error, ~r/missing required paths/, fn ->
      Impact.run!(workspace, :check, [], options)
    end
  end

  test "unresolved directory symlinks and missing explicit inputs cannot yield a pass", %{
    root: root
  } do
    workspace = config(root)
    options = opts("true", only_projects: ["a"])
    File.ln_s!(".", Path.join(root, "a/lib/linked.ex"))
    for _ <- 1..2, do: assert([_] = Impact.run!(workspace, :check, [], options).executed_results)
    File.rm!(Path.join(root, "a/lib/linked.ex"))
    workspace = config(root, inputs: ["missing-config"])
    for _ <- 1..2, do: assert([_] = Impact.run!(workspace, :check, [], options).executed_results)
  end

  test "failure revokes prior evidence even at the same command identity", %{root: root} do
    workspace = config(root)
    options = opts("test ! -e .blitz/fail", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    File.mkdir_p!(Path.join(root, "a/.blitz"))
    File.touch!(Path.join(root, "a/.blitz/fail"))

    assert_raise Error, fn ->
      Impact.run!(workspace, :check, [], Keyword.put(options, :force, true))
    end

    File.rm!(Path.join(root, "a/.blitz/fail"))
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
  end

  test "input mutation during successful validation prevents publication", %{root: root} do
    options = opts("printf x >> lib/input.ex", only_projects: ["a"])

    for _ <- 1..2 do
      result = Impact.run!(config(root), :check, [], options)
      assert [%{exit_code: 0}] = result.executed_results
      assert result.skipped == 0
    end
  end

  test "required outputs must exist both at skip and publication", %{root: root} do
    workspace =
      config(root,
        tasks: [
          check: [
            args: ["test"],
            read_only?: true,
            required_outputs: ["_build/proof"],
            resources: [cpu: 1, memory_mib: 32]
          ]
        ]
      )

    options = opts("mkdir -p _build; touch _build/proof", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    assert 1 = Impact.run!(workspace, :check, [], options).skipped
    File.rm!(Path.join(root, "a/_build/proof"))
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    File.rm!(Path.join(root, "a/_build/proof"))
    absent = opts("true", only_projects: ["a"])
    for _ <- 1..2, do: assert([_] = Impact.run!(workspace, :check, [], absent).executed_results)
  end

  test "dry-run never creates evidence or evaluates a nonliteral lockfile", %{root: root} do
    marker = Path.join(root, "evaluated")
    File.write!(Path.join(root, "a/mix.lock"), "File.write!(#{inspect(marker)}, \"bad\")")
    options = opts("true", only_projects: ["a"], dry_run: true)
    result = Impact.run!(config(root), :check, [], options)
    assert %{selected: 1, skipped: 0} = result
    refute File.exists?(Path.join(root, ".blitz"))
    refute File.exists?(marker)

    assert [_] =
             Impact.run!(config(root), :check, [], Keyword.delete(options, :dry_run)).executed_results

    assert %{selected: 1, skipped: 0} = Impact.run!(config(root), :check, [], options)
    refute File.exists?(marker)
    File.rm!(Path.join(root, "a/mix.lock"))

    assert [_] =
             Impact.run!(config(root), :check, [], opts("true", only_projects: ["a"])).executed_results

    assert %{selected: 0, skipped: 1} = Impact.run!(config(root), :check, [], options)
  end

  test "exclusive store ownership and malformed passes fail closed", %{root: root} do
    workspace = config(root)
    options = opts("true", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    store = Store.new(root, [])

    Store.with_lock(store, fn _fresh_index? ->
      assert_raise ArgumentError, ~r/state is locked/, fn ->
        Impact.run!(workspace, :check, [], options)
      end

      assert %{selected: 0, skipped: 1} =
               Impact.run!(workspace, :check, [], Keyword.put(options, :dry_run, true))
    end)

    [record] = Path.wildcard(Path.join(store.root, "states/*.json"))
    File.write!(record, "invalid evidence")
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
  end

  test "store never adopts an unrelated directory", %{root: root} do
    directory = Path.join(root, "unrelated")
    File.mkdir_p!(Path.join(directory, "passes"))
    sentinel = Path.join(directory, "passes/keep")
    File.write!(sentinel, "keep")

    assert_raise ArgumentError, ~r/refusing to adopt nonempty state directory/, fn ->
      Impact.run!(config(root), :check, [], opts("true", store_dir: directory))
    end

    assert File.read!(sentinel) == "keep"
    refute File.exists?(Path.join(directory, "lock"))

    assert_raise ArgumentError, ~r/state directory cannot contain/, fn ->
      Impact.plan(config(root), :check, [], store_dir: root)
    end
  end

  test "format is a writer unless Mix receives an enabled check flag", %{root: root} do
    workspace =
      config(root, tasks: [format: [args: ["format"], evidence: "fixture-format"]])

    opts = [only_projects: ["a"]]

    assert [%{decisions: [%{decision: :run, semantics: {:validation, :format}}]}] =
             Impact.plan(workspace, :format, ["--check-formatted"], opts).stages

    for args <- [
          ["--check-formatted", "--no-check-formatted", "example.ex"],
          ["--", "example.ex", "--check-formatted"]
        ] do
      assert [%{decisions: [%{decision: :run, semantics: :writer}]}] =
               Impact.plan(workspace, :format, args, opts).stages
    end
  end

  test "real Mix tasks run directly and reuse verified evidence", %{root: root} do
    project = Path.join(root, "a")

    File.write!(Path.join(project, "mix.exs"), """
    defmodule Fixture.MixProject do
      use Mix.Project
      def project, do: [app: :blitz_fixture, version: "0.1.0"]
    end
    """)

    File.mkdir_p!(Path.join(project, "test"))
    File.write!(Path.join(project, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(project, "test/smoke_test.exs"), """
    defmodule Fixture.SmokeTest do
      use ExUnit.Case, async: true
      test "runs", do: assert(1 + 1 == 2)
    end
    """)

    workspace =
      config(root,
        projects: ["a"],
        tasks: [
          check: [
            args: ["test", "--seed", "0"],
            mix_env: :test,
            resources: [cpu: 1, memory_mib: 256]
          ]
        ]
      )

    assert :ok = MixWorkspace.run!(workspace, :check, [], @runner)
    refute File.exists?(Path.join(root, ".blitz"))

    assert [%{exit_code: 0}] =
             Impact.run!(workspace, :check, [], runner: @runner).executed_results

    assert 1 = Impact.run!(workspace, :check, [], runner: @runner).skipped
  end

  test "valid skip releases a same-id successor and a writer invalidates changed inputs", %{
    root: root
  } do
    workspace = config(root)
    options = opts("true", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    [first, second] = Impact.run_many!(workspace, [:check, :another], options)
    assert first.executed_results == []
    assert 1 = first.skipped
    assert [_] = second.executed_results

    writer =
      Keyword.update!(workspace, :tasks, fn tasks ->
        Keyword.put(tasks, :mutate, args: ["format"], preflight?: false)
      end)

    assert [_] =
             Impact.run!(
               writer,
               :mutate,
               [],
               opts("echo x >> lib/input.ex", only_projects: ["a"])
             ).executed_results

    assert [_] = Impact.run!(workspace, :another, [], options).executed_results
  end

  test "acquisition is an actual command; missing prerequisites block validation", %{root: root} do
    File.write!(Path.join(root, "a/mix.lock"), "%{}")

    workspace =
      config(root,
        tasks: [
          deps_get: [args: ["deps.get"], read_only?: true, resources: [cpu: 1, memory_mib: 32]],
          check: [
            args: ["test"],
            requires: ["mix.lock", "deps/demo/mix.exs"],
            read_only?: true,
            resources: [cpu: 1, memory_mib: 32]
          ]
        ]
      )

    assert [%{task: :deps_get}, %{task: :check}] = MixWorkspace.plan(workspace, :check)
    options = opts("true", only_projects: ["a"])

    assert_raise Error, ~r/missing required paths/, fn ->
      Impact.run!(workspace, :check, [], options)
    end

    mapped = fn command ->
      script =
        if hd(command.args) == "deps.get",
          do: "mkdir -p deps/demo; touch deps/demo/mix.exs mix.lock",
          else: "true"

      mapper(script).(command)
    end

    result = Impact.run!(workspace, :check, [], Keyword.put(options, :command_mapper, mapped))
    assert [%{exit_code: 0}, %{exit_code: 0}] = result.executed_results
  end

  @capacity Blitz.Resources.detect()
  @tag skip: @capacity.cpu < 2 or is_nil(@capacity.memory_mib) or @capacity.memory_mib < 128
  test "read-only stages overlap projects but finalize same-id predecessors first", %{root: root} do
    alias Blitz.TestSupport.CommandGate, as: Gate
    workspace = config(root)

    mapped = fn command ->
      label = command.id <> "-" <> hd(command.args)
      %{command | command: "sh", args: ["-c", "printf '%s\\n' \"$0\"", label]}
    end

    options = [runner: [budget: [cpu: 2]], command_mapper: mapped]

    Gate.with_gate(fn gate ->
      task = Gate.run(gate, fn -> Impact.run_many!(workspace, [:check, :another], options) end)
      %{"a-test" => a, "b-test" => b} = Gate.starts(gate, ["a-test", "b-test"])
      Gate.release(a)
      Gate.completion(gate, "a")
      %{"a-format" => next_a} = Gate.starts(gate, ["a-format"])
      Gate.release(next_a)
      Gate.completion(gate, "a")
      Gate.release(b)
      Gate.completion(gate, "b")
      %{"b-format" => next_b} = Gate.starts(gate, ["b-format"])
      Gate.release(next_b)
      Gate.completion(gate, "b")
      assert [first, second] = Gate.await(task)
      assert Enum.map(first.executed_results, & &1.project_path) == ["a", "b"]
      assert Enum.map(second.executed_results, & &1.project_path) == ["a", "b"]
    end)
  end
end
