defmodule Blitz.TestStateTest do
  use ExUnit.Case, async: true

  alias Blitz.TestSupport.Fixture

  setup context do
    Fixture.setup_dir(context)
  end

  import Blitz.TestSupport.ImpactFixture

  alias Blitz.Command
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestSupport.CommandGate, as: Gate
  alias Blitz.TestState.{FileFingerprint, Git, Hash, Store}

  test "hashing is deterministic for map key order" do
    assert Hash.hash("sample", %{b: 2, a: 1}) == Hash.hash("sample", %{a: 1, b: 2})
    refute Hash.hash("sample", [1, 2]) == Hash.hash("sample", [2, 1])
  end

  test "store coverage only follows latest passed result for exact task state" do
    with_tmp_workspace(fn root ->
      store = Store.new(root)
      task_state_hash = Hash.hash("task", %{project: "apps/demo", task: "test"})

      refute Store.covered?(store, task_state_hash)

      Store.append_result!(store, %{
        task_state_hash: task_state_hash,
        project_path: "apps/demo",
        task: "test",
        status: "passed"
      })

      assert Store.covered?(store, task_state_hash)

      Store.append_result!(store, %{
        task_state_hash: task_state_hash,
        project_path: "apps/demo",
        task: "test",
        status: "failed"
      })

      refute Store.covered?(store, task_state_hash)
    end)
  end

  test "compact store retention keeps only indexes and prunes stale artifacts" do
    with_tmp_workspace(fn root ->
      store = Store.new(root)
      kept_hash = Hash.hash("task", %{project: "apps/demo", task: "test"})
      stale_hash = Hash.hash("task", %{project: "apps/old", task: "test"})

      Store.ensure_store!(store)
      File.mkdir_p!(Path.join([store.root, "commits"]))
      File.mkdir_p!(Path.join([store.root, "output"]))
      File.write!(Path.join(store.root, "results.ndjson"), "stale\n")

      Store.append_result!(store, %{
        repo_commit: "abc123",
        task_state_hash: kept_hash,
        project_path: "apps/demo",
        task: "test",
        status: "passed",
        output_tail: String.duplicate("x", 4_096)
      })

      Store.append_result!(store, %{
        task_state_hash: stale_hash,
        project_path: "apps/old",
        task: "test",
        status: "passed"
      })

      Store.with_lock(store, fn _fresh_index? ->
        Store.prune!(store, keep_task_state_hashes: [kept_hash])
      end)

      assert Store.covered?(store, kept_hash)
      refute Store.covered?(store, stale_hash)
      refute File.exists?(Path.join(store.root, "results.ndjson"))
      refute File.exists?(Path.join(store.root, "commits"))
      refute File.exists?(Path.join(store.root, "output"))
    end)
  end

  test "audit store retention keeps append streams when explicitly requested" do
    with_tmp_workspace(fn root ->
      store = Store.new(root, retention: :audit)
      task_state_hash = Hash.hash("task", %{project: "apps/demo", task: "test"})

      Store.append_result!(store, %{
        repo_commit: "abc123",
        task_state_hash: task_state_hash,
        project_path: "apps/demo",
        task: "test",
        status: "passed"
      })

      assert File.exists?(Path.join(store.root, "results.ndjson"))
      assert File.exists?(Path.join([store.root, "commits", "abc123.ndjson"]))
      assert Store.covered?(store, task_state_hash)
    end)
  end

  @tag :private_dir
  test "pruning retains only surviving valid references and preserves audit history", %{
    tmp_dir: root
  } do
    store = Store.new(root, retention: :audit)

    records = [
      {:old, ".", "test", "passed", 1},
      {:middle, ".", "test", "passed", 2},
      {:newest, ".", "test", "passed", 3},
      {:other_project, "apps/other", "test", "passed", 1},
      {:other_task, ".", "compile", "passed", 1},
      {:filtered, "apps/filtered", "test", "passed", 9},
      {:failed, ".", "test", "failed", 10},
      {:malformed, ".", "test", "passed", 11},
      {:wrong_digest, ".", "test", "passed", 12},
      {:revoked, ".", "test", "passed", 13}
    ]

    digests =
      Map.new(records, fn {name, project, task, status, timestamp} ->
        digest = Hash.hash("prune state", name)

        Store.append_result!(store, %{
          task_state_hash: digest,
          project_path: project,
          task: task,
          status: status,
          repo_commit: "abc123"
        })

        rewrite_timestamp!(state_record_path(store, digest), timestamp)
        {name, digest}
      end)

    digests = Map.put(digests, :missing, Hash.hash("prune state", :missing))
    File.write!(state_record_path(store, digests.malformed), "not json")
    wrong = state_record_path(store, digests.wrong_digest)

    File.write!(
      wrong,
      JSON.encode!(Map.put(JSON.decode!(File.read!(wrong)), "task_state_hash", digests.newest))
    )

    Store.revoke!(store, digests.revoked)

    references = [
      {:shared_a, [:newest, :middle, :other_project], 30},
      {:shared_b, [:newest, :other_task], 29},
      {:manifest_limit, [:middle], 1},
      {:filtered_manifest, [:newest], 40},
      {:history_removed, [:old], 50},
      {:filtered_state, [:filtered], 51},
      {:failed, [:failed], 52},
      {:malformed, [:malformed], 53},
      {:wrong_digest, [:wrong_digest], 54},
      {:revoked, [:revoked], 55},
      {:missing, [:missing], 56},
      {:bad_manifest, [:newest], 57}
    ]

    manifests =
      Map.new(references, fn {name, states, timestamp} ->
        digest = Hash.hash("prune manifest", name)

        Store.write_pipeline_manifest!(store, %{
          pipeline_hash: digest,
          status: "passed",
          total_commands: length(states),
          task_state_hashes: Enum.map(states, &Map.fetch!(digests, &1))
        })

        rewrite_timestamp!(manifest_record_path(store, digest), timestamp)
        {name, digest}
      end)

    File.write!(manifest_record_path(store, manifests.bad_manifest), "{}")

    workspace = Hash.hash("prune workspace", 1)

    entries =
      Enum.map(records, fn {name, project, task, _, _} ->
        %{project_path: project, task: task, task_state_hash: Map.fetch!(digests, name)}
      end)

    entries = entries ++ [%{task_state_hash: digests.missing}, %{task: "invalid"}]

    Store.write_clean_baseline!(store, %{
      workspace_state_hash: workspace,
      entries: entries,
      sentinel: "preserved"
    })

    audit = File.read!(Path.join(store.root, "results.ndjson"))
    commit_audit = File.read!(Path.join(store.root, "commits/abc123.ndjson"))

    Store.with_lock(store, fn _fresh_index? ->
      Store.prune!(store,
        keep_per_task: 2,
        keep_manifests: 2,
        keep_task_state_hashes: Map.values(Map.delete(digests, :filtered)),
        keep_pipeline_hashes: Map.values(Map.delete(manifests, :filtered_manifest))
      )
    end)

    retained = Enum.map([:middle, :newest, :other_project, :other_task], &Map.fetch!(digests, &1))

    assert Enum.sort(Enum.filter(Map.values(digests), &Store.covered?(store, &1))) ==
             Enum.sort(retained)

    assert Enum.sort(Path.wildcard(Path.join(store.root, "states/*.json"))) ==
             Enum.sort(Enum.map(retained, &state_record_path(store, &1)))

    assert Enum.sort(Path.wildcard(Path.join(store.root, "manifests/*.json"))) ==
             Enum.sort(
               Enum.map(
                 [manifests.shared_a, manifests.shared_b],
                 &manifest_record_path(store, &1)
               )
             )

    assert {:ok, _} = Store.pipeline_manifest(store, manifests.shared_a)
    assert {:ok, _} = Store.pipeline_manifest(store, manifests.shared_b)
    assert {:ok, entries} = Store.latest_clean_baseline(store, workspace)
    assert Enum.sort(Enum.map(entries, & &1["task_state_hash"])) == Enum.sort(retained)

    assert JSON.decode!(File.read!(Path.join(store.root, "baseline.json")))["sentinel"] ==
             "preserved"

    Store.with_lock(store, fn _fresh_index? ->
      Store.prune!(store, keep_per_task: 0, keep_manifests: 0)
    end)

    assert Path.wildcard(Path.join(store.root, "states/*.json")) == []
    assert Path.wildcard(Path.join(store.root, "manifests/*.json")) == []
    assert :error = Store.latest_clean_baseline(store, workspace)
    refute File.exists?(Path.join(store.root, "baseline.json"))
    assert File.read!(Path.join(store.root, "results.ndjson")) == audit
    assert File.read!(Path.join(store.root, "commits/abc123.ndjson")) == commit_audit
  end

  @tag :private_dir
  test "unlimited retention and deterministic ties preserve independent histories", %{
    tmp_dir: root
  } do
    store = Store.new(root, keep_per_task: :infinity, keep_manifests: :infinity)

    groups =
      for {project, task} <- [{".", "test"}, {".", "compile"}, {"other", "test"}] do
        hashes =
          for n <- 1..34 do
            digest = Hash.hash("unlimited state", {project, task, n})

            Store.append_result!(store, %{
              task_state_hash: digest,
              project_path: project,
              task: task,
              status: "passed"
            })

            rewrite_timestamp!(state_record_path(store, digest), 1)
            digest
          end

        hashes
      end

    for n <- 1..65 do
      digest = Hash.hash("unlimited manifest", n)

      Store.write_pipeline_manifest!(store, %{
        pipeline_hash: digest,
        status: "passed",
        total_commands: 1,
        task_state_hashes: [Enum.max(hd(groups))]
      })

      rewrite_timestamp!(manifest_record_path(store, digest), 1)
    end

    Store.with_lock(store, fn _fresh_index? -> Store.prune!(store) end)
    assert length(Path.wildcard(Path.join(store.root, "states/*.json"))) == 102
    assert length(Path.wildcard(Path.join(store.root, "manifests/*.json"))) == 65

    Store.with_lock(store, fn _fresh_index? ->
      Store.prune!(store, keep_per_task: 1, keep_manifests: 1)
    end)

    kept = Enum.map(groups, &Enum.max/1)

    assert Enum.sort(Path.wildcard(Path.join(store.root, "states/*.json"))) ==
             Enum.sort(Enum.map(kept, &state_record_path(store, &1)))

    manifest = Enum.max(for n <- 1..65, do: Hash.hash("unlimited manifest", n))

    assert Path.wildcard(Path.join(store.root, "manifests/*.json")) == [
             manifest_record_path(store, manifest)
           ]
  end

  @tag :private_dir
  test "pruning does not continue with an assumed retention set after deletion failure", %{
    tmp_dir: root
  } do
    store = Store.new(root)
    digest = Hash.hash("invalid state directory", 1)
    Store.ensure_store!(store)
    # File.rm cannot remove this directory as if it were a passing record.
    File.mkdir!(state_record_path(store, digest))
    manifest = Hash.hash("invalid manifest reference", 1)

    Store.write_pipeline_manifest!(store, %{
      pipeline_hash: manifest,
      status: "passed",
      total_commands: 1,
      task_state_hashes: [digest]
    })

    before = File.read!(manifest_record_path(store, manifest))

    assert_raise File.Error, fn ->
      Store.with_lock(store, fn _fresh_index? -> Store.prune!(store) end)
    end

    assert File.read!(manifest_record_path(store, manifest)) == before
    refute File.exists?(Path.join(store.root, "lock"))
  end

  test "store defaults ignore process env and use explicit options" do
    with_tmp_workspace(fn root ->
      store = Store.new(root)

      audit_store =
        Store.new(root, store_dir: Path.join(root, "custom_state"), retention: "audit")

      assert store.root == Path.join(root, ".blitz/state")
      assert store.retention == :compact
      assert audit_store.root == Path.join(root, "custom_state")
      assert audit_store.retention == :audit
    end)
  end

  test "git metadata and file discovery ignore the blitz store" do
    with_tmp_workspace(fn root ->
      git!(root, ["init"])
      git!(root, ["config", "user.email", "test@example.com"])
      git!(root, ["config", "user.name", "Test User"])

      File.write!(Path.join(root, "mix.exs"), "defmodule Demo.MixProject do\nend\n")
      git!(root, ["add", "mix.exs"])
      git!(root, ["commit", "-m", "initial"])

      File.mkdir_p!(Path.join([root, ".blitz", "state"]))
      File.write!(Path.join([root, ".blitz", "state", "results.ndjson"]), "{}\n")

      refute Git.metadata(root).dirty?
      assert {:ok, []} = Git.changed_files(root)
      assert {:ok, files} = Git.repo_files(root)
      refute Enum.any?(files, &String.starts_with?(&1, ".blitz/"))
    end)
  end

  test "task-specific hashes skip compile for docs-only changes" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo")
      workspace = workspace_config(root)
      store = Store.new(root)

      compile_hash = task_state_hash(workspace, :compile, "apps/demo")
      docs_hash = task_state_hash(workspace, :docs, "apps/demo")

      Store.append_result!(store, passed_record(compile_hash, "apps/demo", :compile))
      Store.append_result!(store, passed_record(docs_hash, "apps/demo", :docs))

      File.write!(Path.join(root, "apps/demo/README.md"), "# Demo\n\n")

      compile_decision =
        decision(workspace, :compile, "apps/demo", changed_files: ["apps/demo/README.md"])

      docs_decision =
        decision(workspace, :docs, "apps/demo", changed_files: ["apps/demo/README.md"])

      assert compile_decision.decision == :skip
      assert docs_decision.decision == :run
      assert docs_decision.reason =~ "README.md"

      Store.append_result!(
        store,
        passed_record(docs_decision.task_state_hash, "apps/demo", :docs)
      )

      covered_docs_decision =
        decision(workspace, :docs, "apps/demo", changed_files: ["apps/demo/README.md"])

      assert covered_docs_decision.decision == :skip
      assert covered_docs_decision.reason == "exact passed task state exists"
    end)
  end

  test "deps_get hash ignores lockfile output while compile keeps it" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo")
      workspace = workspace_config(root)

      deps_get_before = task_state_hash(workspace, :deps_get, "apps/demo")
      compile_before = task_state_hash(workspace, :compile, "apps/demo")

      File.write!(Path.join(root, "apps/demo/mix.lock"), "%{\"jason\": :updated}\n")

      assert task_state_hash(workspace, :deps_get, "apps/demo") == deps_get_before
      refute task_state_hash(workspace, :compile, "apps/demo") == compile_before
    end)
  end

  test "deps_get hash ignores local dependency source while compile keeps it" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/alpha")
      create_mix_project!(root, "apps/bravo", deps: ~s([{:apps_alpha, path: "../alpha"}]))
      workspace = workspace_config(root)

      deps_get_before = task_state_hash(workspace, :deps_get, "apps/bravo")
      compile_before = task_state_hash(workspace, :compile, "apps/bravo")

      File.write!(Path.join(root, "apps/alpha/lib/apps_alpha.ex"), """
      defmodule AppsAlpha do
        def ok?, do: :changed
      end
      """)

      assert task_state_hash(workspace, :deps_get, "apps/bravo") == deps_get_before
      refute task_state_hash(workspace, :compile, "apps/bravo") == compile_before
    end)
  end

  test "child project docs hash changes when existing child README content changes" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo")
      File.write!(Path.join(root, "apps/demo/README.md"), "# Demo\n\nFirst\n")

      workspace = workspace_config(root)
      docs_before = task_state_hash(workspace, :docs, "apps/demo")

      File.write!(Path.join(root, "apps/demo/README.md"), "# Demo\n\nSecond\n")

      refute task_state_hash(workspace, :docs, "apps/demo") == docs_before
    end)
  end

  test "sibling repository source changes alter external project task hashes" do
    with_tmp_workspace(fn root ->
      sibling_root = root <> "_sibling"

      try do
        create_mix_project!(root, ".")
        create_mix_project!(sibling_root, ".")
        init_git!(root)
        init_git!(sibling_root)

        workspace =
          root
          |> workspace_config()
          |> Keyword.put(:projects, [".", sibling_root])

        compile_before = task_state_hash(workspace, :compile, sibling_root)

        File.write!(Path.join(sibling_root, "lib/root.ex"), """
        defmodule Root do
          def ok?, do: :changed
        end
        """)

        refute task_state_hash(workspace, :compile, sibling_root) == compile_before
      after
        File.rm_rf!(sibling_root)
      end
    end)
  end

  test "operator source overlay changes invalidate dependency-sensitive task state" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo")
      File.write!(Path.join(root, ".gitignore"), ".mix_workspace_ops/\n")
      init_git!(root)
      workspace = workspace_config(root)
      before = task_state_hash(workspace, :compile, "apps/demo")
      overlay = Path.join(root, ".mix_workspace_ops/sources.tsv")
      File.mkdir_p!(Path.dirname(overlay))

      File.write!(
        overlay,
        "mix_workspace_ops\t1\ncatalog_digest\tone\ntarget\tdemo\nmode\tlocal\n"
      )

      local = task_state_hash(workspace, :compile, "apps/demo")
      refute local == before

      File.write!(
        overlay,
        "mix_workspace_ops\t1\ncatalog_digest\ttwo\ntarget\tdemo\nmode\tgit\n"
      )

      refute task_state_hash(workspace, :compile, "apps/demo") == local
    end)
  end

  test "run_many writes a clean commit manifest and skips the next identical clean pipeline after verifying mapped commands" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      git!(root, ["init"])
      git!(root, ["config", "user.email", "test@example.com"])
      git!(root, ["config", "user.name", "Test User"])
      git!(root, ["add", "."])
      git!(root, ["commit", "-m", "initial"])

      workspace = workspace_config(root)
      parent = self()

      mapper = fn %Command{} = command ->
        send(parent, {:mapped, command.id})
        %Command{command | command: "sh", args: ["-c", "true"]}
      end

      assert [%{selected: 1, skipped: 0, total: 1}] =
               Impact.run_many!(workspace, [{:compile, []}],
                 command_mapper: mapper,
                 runner: [announce?: false, emit_output?: false]
               )

      assert_received {:mapped, "."}

      assert [%{selected: 0, skipped: 1, total: 1, fast_skipped?: true}] =
               Impact.run_many!(workspace, [{:compile, []}],
                 command_mapper: mapper,
                 runner: [announce?: false, emit_output?: false]
               )

      assert_received {:mapped, "."}
    end)
  end

  @capacity Blitz.Resources.detect()
  @tag :scheduler_regression
  @tag skip: @capacity.cpu < 2 or is_nil(@capacity.memory_mib) or @capacity.memory_mib < 256
  test "run_many overlaps task families across projects while keeping per-project order" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/alpha")
      init_git!(root)

      workspace = workspace_config(root)

      mapper = fn %Command{} = command ->
        task = task_name_from_args(command.args)
        label = task <> "_" <> command.id
        fixture = Gate.command(command.id, label)
        %Command{command | command: fixture.command, args: fixture.args}
      end

      Gate.with_gate(fn gate ->
        task =
          Gate.run(gate, fn ->
            Impact.run_many!(workspace, [{:compile, []}, {:test, []}],
              command_mapper: mapper,
              runner: [
                budget: [cpu: 2],
                announce?: true,
                emit_output?: true,
                prefix_output?: true
              ]
            )
          end)

        %{"compile_." => root_compile, "compile_apps/alpha" => alpha_compile} =
          Gate.starts(gate, ["compile_.", "compile_apps/alpha"])

        Gate.release(alpha_compile)
        Gate.completion(gate, "apps/alpha")
        %{"test_apps/alpha" => alpha_test} = Gate.starts(gate, ["test_apps/alpha"])
        Gate.release(alpha_test)
        Gate.completion(gate, "apps/alpha")
        Gate.release(root_compile)
        Gate.completion(gate, ".")
        %{"test_." => root_test} = Gate.starts(gate, ["test_."])
        Gate.release(root_test)

        assert [%{selected: 2}, %{selected: 2}] = Gate.await(task)
      end)
    end)
  end

  test "clean run writes a baseline ledger with project task entries" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo", readme: "# Demo\n")
      init_git!(root)

      workspace = workspace_config(root)

      seed_clean_baseline!(workspace)

      baseline_path = Path.join([Store.new(root).root, "baseline.json"])
      assert File.exists?(baseline_path)

      baseline = File.read!(baseline_path)
      assert JSON.decode!(baseline)["status"] == "passed"
      assert baseline =~ ~s("project_path":"apps/demo")
      assert baseline =~ ~s("task":"compile")
      assert baseline =~ ~s("task_state_hash":)
    end)
  end

  test "first dirty README execution from clean baseline runs only owner docs" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo", readme: "# Demo\n\nBefore\n")
      create_mix_project!(root, "apps/other", readme: "# Other\n")
      init_git!(root)

      workspace = workspace_config(root)
      log_path = Path.join(root, ".blitz/executed.log")
      mapper = recording_command_mapper(log_path)
      task_specs = ci_task_specs_with_root_test_split()

      seed_clean_baseline!(workspace, task_specs,
        command_mapper: mapper,
        runner: [announce?: false, emit_output?: false]
      )

      File.rm!(log_path)

      File.write!(Path.join(root, "apps/demo/README.md"), "# Demo\n\nAfter\n")

      Impact.run_many!(workspace, task_specs,
        command_mapper: mapper,
        runner: [announce?: false, emit_output?: false]
      )

      assert read_executions(log_path) == [%{task: "docs", project: "apps/demo"}]

      File.rm!(log_path)

      Impact.run_many!(workspace, task_specs,
        command_mapper: mapper,
        runner: [announce?: false, emit_output?: false]
      )

      assert read_executions(log_path) == []
    end)
  end

  test "first dirty child README execution skips root tasks even when root depends on child" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".", deps: ~s([{:apps_demo, path: "apps/demo"}]))
      create_mix_project!(root, "apps/demo", readme: "# Demo\n\nBefore\n")
      create_mix_project!(root, "apps/other", readme: "# Other\n")
      init_git!(root)

      workspace = workspace_config(root)
      log_path = Path.join(root, ".blitz/executed.log")
      mapper = recording_command_mapper(log_path)
      task_specs = ci_task_specs_with_root_test_split()

      seed_clean_baseline!(workspace, task_specs,
        command_mapper: mapper,
        runner: [announce?: false, emit_output?: false]
      )

      File.rm!(log_path)

      File.write!(Path.join(root, "apps/demo/README.md"), "# Demo\n\nAfter\n")

      Impact.run_many!(workspace, task_specs,
        command_mapper: mapper,
        runner: [announce?: false, emit_output?: false]
      )

      assert read_executions(log_path) == [%{task: "docs", project: "apps/demo"}]
    end)
  end

  test "first dirty source execution cascades dependency-sensitive tasks only" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/alpha")
      create_mix_project!(root, "apps/bravo", deps: ~s([{:apps_alpha, path: "../alpha"}]))
      create_mix_project!(root, "apps/charlie")
      init_git!(root)

      workspace = workspace_config(root)
      log_path = Path.join(root, ".blitz/executed.log")
      mapper = recording_command_mapper(log_path)
      task_specs = ci_task_specs_with_root_test_split()

      seed_clean_baseline!(workspace, task_specs,
        command_mapper: mapper,
        runner: [announce?: false, emit_output?: false]
      )

      File.rm!(log_path)

      File.write!(Path.join(root, "apps/alpha/lib/apps_alpha.ex"), """
      defmodule AppsAlpha do
        def ok?, do: :changed
      end
      """)

      Impact.run_many!(workspace, task_specs,
        command_mapper: mapper,
        runner: [announce?: false, emit_output?: false]
      )

      executions = read_executions(log_path)

      assert projects_for(executions, "deps_get") == []
      assert projects_for(executions, "format") == ["apps/alpha"]
      assert projects_for(executions, "credo") == ["apps/alpha"]

      for task <- ["compile", "test", "dialyzer", "docs"] do
        assert projects_for(executions, task) == ["apps/alpha", "apps/bravo"]
      end

      refute Enum.any?(executions, &(&1.project == "apps/charlie"))
      refute Enum.any?(executions, &(&1.project == "."))

      for task <- [:compile, :test, :dialyzer, :docs],
          plan = Impact.plan(workspace, task, [], command_mapper: &noop_command/1),
          project <- ["apps/alpha", "apps/bravo"] do
        decision = decision_for(plan, task, project)
        assert decision.reason =~ "apps/alpha/lib/apps_alpha.ex"
      end
    end)
  end

  test "first dirty mix.exs execution cascades dependency-sensitive tasks only" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/alpha")
      create_mix_project!(root, "apps/bravo", deps: ~s([{:apps_alpha, path: "../alpha"}]))
      create_mix_project!(root, "apps/charlie")
      init_git!(root)

      workspace = workspace_config(root)
      log_path = Path.join(root, ".blitz/executed.log")
      mapper = recording_command_mapper(log_path)
      task_specs = ci_task_specs_with_root_test_split()

      seed_clean_baseline!(workspace, task_specs,
        command_mapper: mapper,
        runner: [announce?: false, emit_output?: false]
      )

      File.rm!(log_path)

      File.write!(
        Path.join(root, "apps/alpha/mix.exs"),
        mix_project_source("apps/alpha", "[]", "0.1.1")
      )

      Impact.run_many!(workspace, task_specs,
        command_mapper: mapper,
        runner: [announce?: false, emit_output?: false]
      )

      executions = read_executions(log_path)

      assert projects_for(executions, "deps_get") == ["apps/alpha", "apps/bravo"]
      assert projects_for(executions, "format") == ["apps/alpha"]
      assert projects_for(executions, "credo") == ["apps/alpha"]

      for task <- ["compile", "test", "dialyzer", "docs"] do
        assert projects_for(executions, task) == ["apps/alpha", "apps/bravo"]
      end

      refute Enum.any?(executions, &(&1.project == "apps/charlie"))
      refute Enum.any?(executions, &(&1.project == "."))
    end)
  end

  test "hex and git lock entry changes alter dependency-sensitive task hashes" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo")
      workspace = workspace_config(root)

      compile_before = task_state_hash(workspace, :compile, "apps/demo")
      test_before = task_state_hash(workspace, :test, "apps/demo")
      dialyzer_before = task_state_hash(workspace, :dialyzer, "apps/demo")
      docs_before = task_state_hash(workspace, :docs, "apps/demo")

      File.write!(
        Path.join(root, "apps/demo/mix.lock"),
        ~s(%{"jason": {:hex, :jason, "1.4.4", "abc", [], [], "hexpm", "checksum-a"}}\n)
      )

      compile_hex = task_state_hash(workspace, :compile, "apps/demo")
      test_hex = task_state_hash(workspace, :test, "apps/demo")
      dialyzer_hex = task_state_hash(workspace, :dialyzer, "apps/demo")
      docs_hex = task_state_hash(workspace, :docs, "apps/demo")

      refute compile_hex == compile_before
      refute test_hex == test_before
      refute dialyzer_hex == dialyzer_before
      refute docs_hex == docs_before

      File.write!(
        Path.join(root, "apps/demo/mix.lock"),
        ~s(%{"jason": {:git, "https://example.invalid/jason.git", "0123456789abcdef", []}}\n)
      )

      refute task_state_hash(workspace, :compile, "apps/demo") == compile_hex
      refute task_state_hash(workspace, :test, "apps/demo") == test_hex
      refute task_state_hash(workspace, :dialyzer, "apps/demo") == dialyzer_hex
      refute task_state_hash(workspace, :docs, "apps/demo") == docs_hex
    end)
  end

  test "unlocked git dependencies do not receive deterministic skip evidence" do
    with_tmp_workspace(fn root ->
      create_mix_project!(
        root,
        ".",
        deps: ~s([{:jason, git: "https://example.invalid/jason.git", branch: "main"}])
      )

      init_git!(root)
      workspace = workspace_config(root)

      seed_clean_baseline!(workspace, [{:deps_get, []}, {:compile, []}])

      assert task_state_hash(workspace, :deps_get, ".") ==
               task_state_hash(workspace, :deps_get, ".")

      assert task_state_hash(workspace, :compile, ".") ==
               task_state_hash(workspace, :compile, ".")

      compile_decision = baseline_decision(workspace, :compile, ".")
      assert compile_decision.decision == :run
      assert compile_decision.coverage_source == :missing_inputs
      refute compile_decision.baseline_available?
    end)
  end

  test "compact pruning keeps current baseline and removes stale audit artifacts" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo")
      init_git!(root)

      workspace = workspace_config(root)
      seed_clean_baseline!(workspace)

      store = Store.new(root)
      Store.ensure_store!(store)
      File.mkdir_p!(Path.join([store.root, "commits"]))
      File.mkdir_p!(Path.join([store.root, "output"]))
      File.write!(Path.join(store.root, "results.ndjson"), "stale\n")

      Store.with_lock(store, fn _fresh_index? -> Store.prune!(store) end)

      assert File.exists?(Path.join([store.root, "baseline.json"]))
      refute File.exists?(Path.join(store.root, "results.ndjson"))
      refute File.exists?(Path.join(store.root, "commits"))
      refute File.exists?(Path.join(store.root, "output"))
    end)
  end

  defp task_state_hash(workspace, task, project_path) do
    workspace
    |> Impact.plan(task, [])
    |> decision_for(task, project_path)
    |> Map.fetch!(:task_state_hash)
  end

  defp passed_record(task_state_hash, project_path, task) do
    %{
      task_state_hash: task_state_hash,
      project_path: project_path,
      task: Atom.to_string(task),
      status: "passed"
    }
  end

  defp state_record_path(store, digest), do: Path.join([store.root, "states", digest <> ".json"])

  defp manifest_record_path(store, digest),
    do: Path.join([store.root, "manifests", digest <> ".json"])

  defp rewrite_timestamp!(path, timestamp) do
    record = path |> File.read!() |> JSON.decode!() |> Map.put("recorded_at_us", timestamp)
    File.write!(path, JSON.encode!(record))
  end

  @tag :private_dir
  test "Git hints and changed paths respect tracked and ignored nested scopes", %{tmp_dir: root} do
    tracked = Path.join(root, "tracked")
    ignored = Path.join(root, "ignored")
    File.mkdir_p!(tracked)
    File.mkdir_p!(ignored)
    File.write!(Path.join(root, ".gitignore"), "ignored/\n")
    File.write!(Path.join(tracked, "old.ex"), "old")
    File.write!(Path.join(ignored, "mix.exs"), "# ignored project")
    git!(root, ["init"])
    git!(root, ["add", "."])

    git!(root, [
      "-c",
      "user.name=Blitz",
      "-c",
      "user.email=blitz@example.test",
      "commit",
      "-m",
      "initial"
    ])

    base = git!(root, ["rev-parse", "HEAD"]) |> String.trim()

    assert %{repo?: true, dirty?: false} = Git.metadata(tracked)
    assert %{repo?: false, commit: nil} = Git.metadata(ignored)
    assert :unknown = Git.changed_files(ignored)
    File.rm!(Path.join(tracked, "old.ex"))
    File.write!(Path.join(tracked, "new.ex"), "new")
    assert {:ok, ["new.ex", "old.ex"]} = Git.changed_files(tracked)
    git!(root, ["add", "-A"])

    git!(root, [
      "-c",
      "user.name=Blitz",
      "-c",
      "user.email=blitz@example.test",
      "commit",
      "-m",
      "changed"
    ])

    assert {:ok, ["new.ex", "old.ex"]} = Git.changed_files(tracked, base: base, head: "HEAD")
    git!(ignored, ["init"])
    assert %{repo?: true} = Git.metadata(ignored)
  end

  @tag :private_dir
  test "filesystem and Git scans include nested conventional inputs and omit independent projects",
       %{tmp_dir: root} do
    included = [
      "lib/example/doc/parser.ex",
      "lib/example/deps/dep/code.ex",
      "lib/example/_build/output",
      "config/example/settings.exs",
      "config/example/doc/index.html",
      "test/example/test/nested_test.exs"
    ]

    excluded = [
      "_build/output",
      "deps/dep/code.ex",
      "doc/index.html",
      "apps/other/lib/other.ex",
      "lib/state/record",
      "lib/example/.blitz/record"
    ]

    markers = [
      "mix.exs",
      "lib/example/mix.exs",
      "config/example/mix.exs",
      "test/example/mix.exs",
      "apps/other/mix.exs"
    ]

    for path <- markers ++ included ++ excluded do
      absolute = Path.join(root, path)
      File.mkdir_p!(Path.dirname(absolute))
      File.write!(absolute, "# fixture")
    end

    File.write!(Path.join(root, ".gitignore"), "config/example/settings.exs\n")
    scan = fn -> FileFingerprint.project(root, ".", Path.join(root, "lib/state")) end
    filesystem = scan.()
    git!(root, ["init"])
    git!(root, ["add", "."])
    git = scan.()

    for snapshot <- [filesystem, git] do
      assert snapshot.known?
      for path <- included, do: assert(Map.has_key?(snapshot.entries, path), path)
      for path <- excluded, do: refute(Map.has_key?(snapshot.entries, path), path)
    end

    assert filesystem.entries == git.entries
    assert filesystem.test_hash == git.test_hash
    assert filesystem.source_hash == git.source_hash
    assert filesystem.config_hash == git.config_hash
  end

  defp ci_task_specs_with_root_test_split do
    [
      {:deps_get, []},
      {:format, []},
      {:compile, []},
      {:test, [],
       [only_projects: ["apps/alpha", "apps/bravo", "apps/charlie", "apps/demo", "apps/other"]]},
      {:test, [], [only_projects: ["."]]},
      {:credo, []},
      {:dialyzer, []},
      {:docs, []}
    ]
  end

  defp recording_command_mapper(log_path) do
    fn %Command{} = command ->
      task = task_name_from_args(command.args)

      %Command{
        command
        | command: "sh",
          args: [
            "-c",
            "printf '%s\\t%s\\n' \"$1\" \"$2\" >> \"$3\"",
            "record",
            task,
            command.id,
            log_path
          ]
      }
    end
  end

  defp task_name_from_args(["deps.get" | _rest]), do: "deps_get"
  defp task_name_from_args([task | _rest]), do: task
  defp task_name_from_args([]), do: "unknown"

  defp read_executions(log_path) do
    if File.exists?(log_path) do
      log_path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(fn line ->
        [task, project] = String.split(line, "\t", parts: 2)
        %{task: task, project: project}
      end)
      |> Enum.sort_by(&{&1.task, &1.project})
    else
      []
    end
  end

  defp projects_for(executions, task) do
    executions
    |> Enum.filter(&(&1.task == task))
    |> Enum.map(& &1.project)
    |> Enum.sort()
  end
end
