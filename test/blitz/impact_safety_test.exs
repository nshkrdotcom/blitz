defmodule Blitz.ImpactSafetyTest do
  use ExUnit.Case, async: true

  alias Blitz.TestSupport.Fixture

  setup context do
    Fixture.setup_dir(context)
  end

  import Blitz.TestSupport.ImpactFixture

  alias Blitz.MixWorkspace
  alias Blitz.MixWorkspace.DependencyState
  alias Blitz.MixWorkspace.Impact
  alias Blitz.MixWorkspace.ProjectState
  alias Blitz.TestState.{Git, Hash, Store}
  alias Blitz.TestSupport.IsolatedVM

  @runner [announce?: false, emit_output?: false, budget: [cpu: 1]]

  @tag :private_dir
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

  @tag :private_dir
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

    # A previously successful forced task must still be forced next time.
    specs = [{:compile, [], [force: true]}]
    assert [%{selected: 1}] = Impact.run_many!(workspace, specs, opts)
    assert [%{selected: 1}] = Impact.run_many!(workspace, specs, opts)

    File.touch!(Path.join(root, ".blitz/fail"))

    assert_raise Blitz.Error, fn ->
      Impact.run!(workspace, :compile, [], Keyword.put(opts, :force, true))
    end

    File.rm!(Path.join(root, ".blitz/fail"))
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :private_dir
  test "a successful command with changing inputs cannot publish its prior or final state", %{
    tmp_dir: root
  } do
    project!(root, "demo")
    workspace = workspace(root)
    opts = options("printf '# change\\n' >> lib/demo.ex")
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :private_dir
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

  @tag :private_dir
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

  @tag :private_dir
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

  @tag :private_dir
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

  @tag :private_dir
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

  @tag :private_dir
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

  @tag :private_dir
  test "an opaque command preserves passing history for different argv", %{tmp_dir: root} do
    project!(root, "demo")
    config = [root: root, tasks: [compile: [args: ["compile"], preflight?: false]]]

    assert %{executed_results: [%{status: "passed"}]} =
             Impact.run!(config, :compile, [], runner: @runner)

    assert %{executed_results: [%{status: "unverified"}]} =
             Impact.run!(config, :compile, [], options("true"))

    assert %{selected: 0, skipped: 1} = Impact.run!(config, :compile, [], runner: @runner)
  end

  @tag :private_dir
  @tag :slow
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
    refute Git.metadata(root).repo?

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

  @tag :private_dir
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

  @tag :private_dir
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

  @tag :private_dir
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

  @tag :private_dir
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

  @tag :private_dir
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

  @tag :private_dir
  test "unknown fallback revokes equivalent explicit and inherited command contexts", %{
    tmp_dir: root
  } do
    project!(root, "demo")
    config = without_preflight(workspace(root))
    opts = options("test ! -f .blitz/fail")

    assert %{executed_results: [%{status: "passed", task_state_hash: digest}]} =
             Impact.run!(config, :compile, [], opts)

    mix_file = Path.join(root, "mix.exs")
    original = File.read!(mix_file)
    File.write!(mix_file, "not valid Elixir [")
    File.touch!(Path.join(root, ".blitz/fail"))
    mapped = opts[:command_mapper]

    changed =
      Keyword.put(opts, :command_mapper, fn command ->
        command = mapped.(command)
        %{command | env: List.keystore(command.env, "PATH", 0, {"PATH", System.get_env("PATH")})}
      end)

    assert_raise Blitz.Error, fn -> Impact.run!(config, :compile, [], changed) end
    refute Store.covered?(Store.new(root), digest)
    File.write!(mix_file, original)
    File.rm!(Path.join(root, ".blitz/fail"))
    assert %{selected: 1} = Impact.run!(config, :compile, [], opts)
  end

  @tag :private_dir
  test "ignored formatter inputs are observed and real format checks rerun", %{tmp_dir: root} do
    project!(root, "demo")
    File.mkdir_p!(Path.join(root, "templates"))
    path = Path.join(root, "templates/sample.exs")
    File.write!(path, "x = 1\n")
    File.write!(Path.join(root, ".formatter.exs"), ~s([inputs: ["templates/*.exs"]]))
    File.write!(Path.join(root, ".gitignore"), "templates/\n_build/\n.blitz/\n")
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

    config = [
      root: root,
      projects: ["."],
      tasks: [format: [args: ["format", "--check-formatted"], mix_env: :dev]]
    ]

    opts = [runner: @runner]
    assert %{selected: 1} = Impact.run!(config, :format, [], opts)
    assert %{skipped: 1} = Impact.run!(config, :format, [], opts)
    File.write!(path, "x=1\n")
    assert_raise Blitz.Error, fn -> Impact.run!(config, :format, [], opts) end
  end
end
