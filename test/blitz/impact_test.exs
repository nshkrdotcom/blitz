defmodule Blitz.ImpactTest do
  use ExUnit.Case, async: true

  alias Blitz.{Error, MixWorkspace}
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestState.Store

  @runner [announce?: false, emit_output?: false, budget: [cpu: 1]]

  setup do
    base =
      Path.join(File.cwd!(), "tmp/blitz-impact-#{System.unique_integer([:positive, :monotonic])}")

    root = Path.join(base, "workspace")
    for path <- ["a", "b", "../external", "../leaf"], do: project(root, path)
    on_exit(fn -> File.rm_rf!(base) end)
    {:ok, root: root}
  end

  defp project(root, path) do
    dir = Path.expand(path, root)
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "mix.exs"), "# Not evaluated by Blitz\n")
    File.write!(Path.join(dir, "lib/input.ex"), "# input\n")
  end

  defp config(root, overrides \\ []) do
    Keyword.merge(
      [
        root: root,
        projects: ["a", "b"],
        dependencies: %{
          "a" => ["../external"],
          "b" => [],
          "../external" => ["../leaf"],
          "../leaf" => []
        },
        tasks: [
          check: [
            args: ["test"],
            evidence: "fixture-validation",
            resources: [cpu: 1, memory_mib: 32]
          ],
          another: [
            args: ["format", "--check-formatted"],
            evidence: "fixture-format",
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
      [runner: @runner, command_mapper: mapper(script), semantic_key: "fixture-shell"],
      overrides
    )
  end

  test "cold execution, exact skip, and transitive external invalidation", %{root: root} do
    workspace = config(root)
    first = Impact.run!(workspace, :check, [], opts())
    assert Enum.map(first.executed_results, & &1.id) == ["a", "b"]
    assert first.skipped == []
    warm = Impact.run!(workspace, :check, [], opts())
    assert warm.executed_results == []
    assert warm.skipped == [{"a", :current_pass}, {"b", :current_pass}]

    File.write!(Path.expand("../leaf/lib/input.ex", root), "# changed\n")
    dirty = Impact.run!(workspace, :check, [], opts())
    assert Enum.map(dirty.executed_results, & &1.id) == ["a"]
    assert dirty.skipped == [{"b", :current_pass}]
  end

  test "warm skips do not require command resources, forced admission failure revokes", %{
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

    assert [{"a", :current_pass}] = Impact.run!(workspace, :check, [], constrained).skipped

    assert_raise Error, fn ->
      Impact.run!(workspace, :check, [], Keyword.put(constrained, :force, true))
    end

    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
  end

  test "unknown graph nodes never yield reusable evidence", %{root: root} do
    workspace = config(root, dependencies: %{"a" => ["../external"], "b" => []})

    for _ <- 1..2 do
      result = Impact.run!(workspace, :check, [], opts("true", only_projects: ["a"]))
      assert [_] = result.executed_results
      assert result.skipped == []
    end
  end

  test "argv, effective env, lock content and opaque mapper key are evidence inputs", %{
    root: root
  } do
    workspace = config(root)
    options = opts("true", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, ["one"], options).executed_results
    assert [{"a", :current_pass}] = Impact.run!(workspace, :check, ["one"], options).skipped
    assert [_] = Impact.run!(workspace, :check, ["two"], options).executed_results
    File.write!(Path.join(root, "a/mix.lock"), "%{}\n")
    assert [_] = Impact.run!(workspace, :check, ["two"], options).executed_results

    changed =
      Keyword.put(options, :command_mapper, fn command ->
        mapped = mapper("true").(command)
        %{mapped | env: [{"FIXTURE_INPUT", "changed"} | mapped.env]}
      end)

    assert [_] = Impact.run!(workspace, :check, ["two"], changed).executed_results

    assert [_] =
             Impact.run!(workspace, :check, ["two"], Keyword.put(changed, :semantic_key, "other")).executed_results
  end

  test "declared materialized content invalidates even with an unchanged lock", %{root: root} do
    checkout = Path.join(root, "a/deps/demo")
    File.mkdir_p!(checkout)
    File.write!(Path.join(checkout, "mix.exs"), "# checkout")
    File.write!(Path.join(root, "a/mix.lock"), "%{}\n")

    workspace =
      config(root,
        tasks: [
          check: [
            args: ["test"],
            evidence: "materialized",
            requires: ["deps/demo/mix.exs"],
            inputs: ["deps/demo"],
            resources: [cpu: 1, memory_mib: 32]
          ]
        ]
      )

    options = opts("true", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    assert [{"a", :current_pass}] = Impact.run!(workspace, :check, [], options).skipped
    File.write!(Path.join(checkout, "new.ex"), "# changed checkout")
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    File.rm!(Path.join(checkout, "mix.exs"))

    assert_raise Error, ~r/missing required paths/, fn ->
      Impact.run!(workspace, :check, [], options)
    end
  end

  test "internal symlinks and missing explicit inputs cannot yield a pass", %{root: root} do
    workspace = config(root)
    options = opts("true", only_projects: ["a"])
    File.ln_s!("input.ex", Path.join(root, "a/lib/linked.ex"))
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
      assert result.skipped == []
    end
  end

  test "a deadline revokes an old pass and cannot publish a new one", %{root: root} do
    workspace = config(root)
    options = opts("test ! -e .blitz/wait || exec sleep 30", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results

    File.mkdir_p!(Path.join(root, "a/.blitz"))
    File.touch!(Path.join(root, "a/.blitz/wait"))
    forced = Keyword.merge(options, force: true, runner: [timeout: 150] ++ @runner)
    error = assert_raise Error, fn -> Impact.run!(workspace, :check, [], forced) end
    assert [%{failure_kind: :timeout}] = error.failures
    assert [{"a", :run, :no_current_pass}] = Impact.plan(workspace, :check, [], options).planned
  end

  test "required outputs must exist both at skip and publication", %{root: root} do
    workspace =
      config(root,
        tasks: [
          check: [
            args: ["test"],
            evidence: "outputs",
            required_outputs: ["_build/proof"],
            resources: [cpu: 1, memory_mib: 32]
          ]
        ]
      )

    options = opts("mkdir -p _build; touch _build/proof", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    assert [{"a", :current_pass}] = Impact.run!(workspace, :check, [], options).skipped
    File.rm!(Path.join(root, "a/_build/proof"))
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    File.rm!(Path.join(root, "a/_build/proof"))
    absent = opts("true", only_projects: ["a"])
    for _ <- 1..2, do: assert([_] = Impact.run!(workspace, :check, [], absent).executed_results)
  end

  test "dry-run never creates evidence or evaluates child Mix configuration", %{root: root} do
    marker = Path.join(root, "evaluated")
    File.write!(Path.join(root, "a/mix.exs"), "File.write!(#{inspect(marker)}, \"bad\")")
    File.write!(Path.join(root, "a/mix.lock"), "File.write!(#{inspect(marker)}, \"bad\")")
    options = opts("true", only_projects: ["a"], dry_run: true)
    result = Impact.run!(config(root), :check, [], options)
    assert [{"a", :run, :no_current_pass}] = result.planned
    refute File.exists?(Path.join(root, ".blitz"))
    refute File.exists?(marker)

    assert [_] =
             Impact.run!(config(root), :check, [], Keyword.delete(options, :dry_run)).executed_results

    assert [{"a", :skip, :current_pass}] = Impact.run!(config(root), :check, [], options).planned
    refute File.exists?(marker)
  end

  test "exclusive store ownership and malformed passes fail closed", %{root: root} do
    workspace = config(root)
    options = opts("true", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    store = Store.new(root, [])

    Store.with_owner(store, fn _ ->
      assert_raise RuntimeError, ~r/store busy/, fn ->
        Impact.run!(workspace, :check, [], options)
      end

      assert [{"a", :run, :no_current_pass}] =
               Impact.run!(workspace, :check, [], Keyword.put(options, :dry_run, true)).planned
    end)

    [record] = Path.wildcard(Path.join(store.root, "passes/*.pass"))
    File.write!(record, "invalid evidence")
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
  end

  test "store never adopts an unrelated directory", %{root: root} do
    directory = Path.join(root, "unrelated")
    File.mkdir_p!(Path.join(directory, "passes"))
    sentinel = Path.join(directory, "passes/keep")
    File.write!(sentinel, "keep")

    assert_raise ArgumentError, ~r/evidence store must be empty/, fn ->
      Impact.run!(config(root), :check, [], opts("true", store_dir: directory))
    end

    assert File.read!(sentinel) == "keep"
    refute File.exists?(Path.join(directory, "lock"))
    assert_raise ArgumentError, fn -> Store.new(root, store_dir: root) end
  end

  test "format is a writer unless Mix receives an enabled check flag", %{root: root} do
    workspace =
      config(root, tasks: [format: [args: ["format"], evidence: "fixture-format"]])

    opts = [only_projects: ["a"]]

    assert [{"a", :run, :no_current_pass}] =
             Impact.plan(workspace, :format, ["--check-formatted"], opts).planned

    for args <- [
          ["--check-formatted", "--no-check-formatted", "example.ex"],
          ["--", "example.ex", "--check-formatted"]
        ] do
      assert [{"a", :run, :writer}] = Impact.plan(workspace, :format, args, opts).planned
    end
  end

  test "real Mix tasks run directly and reuse only explicitly declared evidence", %{root: root} do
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
      use ExUnit.Case
      test "runs", do: assert(1 + 1 == 2)
    end
    """)

    workspace =
      config(root,
        projects: ["a"],
        dependencies: %{"a" => []},
        tasks: [
          check: [
            args: ["test", "--seed", "0"],
            mix_env: :test,
            evidence: "local fixture",
            resources: [cpu: 1, memory_mib: 256]
          ]
        ]
      )

    assert :ok = MixWorkspace.run!(workspace, :check, [], @runner)
    refute File.exists?(Path.join(root, ".blitz"))

    assert [%{exit_code: 0}] =
             Impact.run!(workspace, :check, [], runner: @runner).executed_results

    assert [{"a", :current_pass}] = Impact.run!(workspace, :check, [], runner: @runner).skipped
  end

  test "unknown writer fences all prior passes, valid skip releases same-id successor", %{
    root: root
  } do
    workspace = config(root)
    options = opts("true", only_projects: ["a"])
    assert [_] = Impact.run!(workspace, :check, [], options).executed_results
    [first, second] = Impact.run_many!(workspace, [:check, :another], options)
    assert first.executed_results == []
    assert [{"a", :current_pass}] = first.skipped
    assert [_] = second.executed_results

    assert [_] =
             Impact.run!(workspace, :check, [], Keyword.delete(options, :semantic_key)).executed_results

    assert [_] = Impact.run!(workspace, :another, [], options).executed_results
  end

  test "acquisition is an actual command; missing prerequisites block validation", %{root: root} do
    workspace =
      config(root,
        tasks: [
          acquire: [args: ["deps.get"], resources: [cpu: 1, memory_mib: 32]],
          check: [
            args: ["test"],
            acquire: :acquire,
            requires: ["mix.lock", "deps/demo/mix.exs"],
            evidence: "acquired",
            resources: [cpu: 1, memory_mib: 32]
          ]
        ]
      )

    assert [%{task: :acquire}, %{task: :check}] = MixWorkspace.plan(workspace, :check)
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

    options = [runner: [budget: [cpu: 2]], command_mapper: mapped, semantic_key: "gate"]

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
      assert Enum.map(first.executed_results, & &1.id) == ["a", "b"]
      assert Enum.map(second.executed_results, & &1.id) == ["a", "b"]
    end)
  end
end
