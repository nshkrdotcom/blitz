defmodule Blitz.DependencyStateTest do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.DependencyFixture
  alias Blitz.LocalLock
  alias Blitz.MixWorkspace.DependencyState
  alias Blitz.MixWorkspace.MixInspector
  alias Blitz.MixWorkspace.ProjectState
  alias Blitz.TestState.{Hash, Store}
  alias Blitz.TestSupport.{Fixture, ObservationFixture}

  @inspection_skip if Blitz.ProcessExecution.supported?(),
                     do: false,
                     else: "bounded child cleanup is unavailable"

  setup do
    %{root: Fixture.temporary!("dependencies")}
  end

  @tag skip: @inspection_skip
  test "fresh children evaluate distinct projects and contexts in either order", %{
    root: root
  } do
    for project <- ["a", "b"] do
      fixture(root, project, [],
        module: "Shared",
        extra: "test_paths: [BlitzRequestHelper.path(Mix.env())],"
      )

      directory = Path.join(root, project)
      mixfile = Path.join(directory, "mix.exs")

      File.write!(Path.join(directory, "helper.exs"), """
      defmodule BlitzRequestHelper do
        def path(env), do: Atom.to_string(env)
      end
      """)

      File.write!(
        mixfile,
        """
        false = :code.is_loaded(Shared.MixProject)
        false = :code.is_loaded(BlitzRequestHelper)
        Code.require_file("helper.exs", __DIR__)
        """ <> File.read!(mixfile)
      )
    end

    order = [{"a", "test"}, {"b", "test"}, {"a", "dev"}, {"b", "dev"}]

    for order <- [order, Enum.reverse(order)] do
      table = LocalLock.new_table(:session_test)
      opts = [counters: table, inherited_env: System.get_env()]

      try do
        for {project, env} <- order do
          effective = command(root, project, env)
          assert {:ok, data} = MixInspector.inspect(effective, opts)
          assert data["context"]["env"] == env
          assert data["paths"]["test"] == [Path.join([root, project, env])]
          assert data["paths"]["mix"] == Path.join([root, project, "mix.exs"])

          assert %{
                   "type" => "tuple",
                   "items" => [
                     %{"type" => "atom", "value" => "app"},
                     %{"type" => "atom", "value" => project}
                   ]
                 } in data["semantic_config"]["common"]

          wrong = put_in(data, ["paths", "mix"], Path.join(root, "wrong/mix.exs"))

          assert {:unknown, :invalid_inspector_schema} =
                   MixInspector.decode_response(JSON.encode!(wrong), effective.cd)
        end

        assert :ets.lookup_element(table, :inspector_subprocesses, 2) == length(order)
      after
        LocalLock.delete_table(table)
      end
    end
  end

  @tag skip: @inspection_skip
  test "persistent VM state cannot contaminate another project inspection", %{root: root} do
    fixture(root, "a", [])

    fixture(root, "b", [],
      extra:
        ~s|test_paths: [if(:persistent_term.get(:blitz_isolation_marker, false), do: "contaminated", else: "test")],|
    )

    mixfile = Path.join(root, "a/mix.exs")

    File.write!(
      mixfile,
      ":persistent_term.put(:blitz_isolation_marker, true)" <>
        <<10>> <> File.read!(mixfile)
    )

    LocalLock.with_table(:persistent_isolation, fn table ->
      opts = [memo: table, counters: table]

      assert {:ok, before} = MixInspector.inspect(command(root, "b"), opts)
      assert {:ok, _} = MixInspector.inspect(command(root, "a"), opts)
      assert {:ok, current} = MixInspector.inspect(command(root, "b"), opts)

      assert before == current
      assert current["paths"]["test"] == [Path.join(root, "b/test")]
      assert :ets.lookup_element(table, :inspector_subprocesses, 2) == 3
      refute :persistent_term.get(:blitz_isolation_marker, false)
    end)
  end

  @tag skip: @inspection_skip
  test "a timed-out fresh inspection does not contaminate the next child", %{root: root} do
    fixture(root, "a", [])
    fixture(root, "b", [], extra: ~s|build_path: (Process.sleep(2000); "_build"),|)
    table = LocalLock.new_table(:fresh_timeout)
    opts = [counters: table]

    try do
      assert {:ok, _} = MixInspector.inspect(command(root, "a"), opts)

      assert {:unknown, _} =
               MixInspector.inspect(
                 command(root, "b"),
                 Keyword.put(opts, :inspector_timeout, 100)
               )

      assert {:ok, _} = MixInspector.inspect(command(root, "a"), opts)
      assert :ets.lookup_element(table, :inspector_subprocesses, 2) == 3
    after
      LocalLock.delete_table(table)
    end
  end

  @tag skip: @inspection_skip
  test "two-hop source, upstream config and lock changes propagate to the consumer", %{root: root} do
    fixture(root, "a", [{:b, path: "../b"}])
    fixture(root, "b", [{:c, path: "../c"}])
    fixture(root, "c", [])
    workspace = workspace(root, ["a", "b", "c"])
    memo = LocalLock.new_table(:two_hop_inspections)
    options = [memo: memo, counters: memo]
    effective = command(root, "a")
    original = ProjectState.snapshot(workspace, effective, options)
    assert original.status == :ok
    assert :ets.lookup_element(memo, :inspector_subprocesses, 2) == 1
    assert original.local_dependencies == ["b"]
    assert length(original.dependency_roots) == 3
    hash = ProjectState.task_hash(original, :test)
    File.write!(Path.join(root, "c/lib/value.ex"), "defmodule Changed do\nend\n")
    changed = ProjectState.snapshot(workspace, effective, options)
    refute hash == ProjectState.task_hash(changed, :test)
    assert original.dependency_declaration_hash == changed.dependency_declaration_hash
    assert :ets.lookup_element(memo, :inspector_subprocesses, 2) == 1
    File.write!(Path.join(root, "b/mix.lock"), "%{}\n# lock bytes changed\n")
    lock_changed = ProjectState.snapshot(workspace, effective, options)
    refute changed.dependency_declaration_hash == lock_changed.dependency_declaration_hash
    assert :ets.lookup_element(memo, :inspector_subprocesses, 2) == 2
    File.mkdir_p!(Path.join(root, "c/config"))
    File.write!(Path.join(root, "c/config/config.exs"), "import Config\n")

    refute ProjectState.task_hash(lock_changed, :test) ==
             ProjectState.task_hash(ProjectState.snapshot(workspace, effective, options), :test)
  end

  test "only structurally valid inspection records enter a new invocation memo", %{root: root} do
    fixture(root, "a", [])
    effective = command(root, "a")
    inspector = ObservationFixture.inspector(root, %{"a" => []})
    {:ok, observation} = inspector.(effective, [])
    memo = LocalLock.new_table(:inspection_record_memo)
    store = Store.new(root)
    {slot, record} = persist_inspection(store, memo, effective, observation)

    opts = [memo: memo, inspection_store: store]
    assert {:ok, ^record} = MixInspector.known_observation(effective, opts)

    disk_opts = Keyword.put(opts, :memo, LocalLock.new_table(:disk_inspection_memo))
    assert {:ok, ^record} = MixInspector.known_observation(effective, disk_opts)

    invalid = Map.put(record["observation"], "aliases", [123])

    corrupt = %{
      record
      | "observation" => invalid,
        "digest" => Hash.hash("inspection-observation", invalid)
    }

    Store.with_owner(store, fn leased ->
      Store.put_inspection!(leased, slot, corrupt)
    end)

    fresh_opts = Keyword.put(opts, :memo, LocalLock.new_table(:new_inspection_memo))
    assert :miss = MixInspector.known_observation(effective, fresh_opts)
    assert :miss = MixInspector.known_observation(effective, fresh_opts)
    assert {:ok, ^record} = MixInspector.known_observation(effective, opts)
  end

  @tag skip: @inspection_skip
  test "warm dependency observations share inventories without carrying them across snapshots", %{
    root: root
  } do
    fixture(root, "a", [{:b, path: "../b"}])
    fixture(root, "b", [])
    Fixture.init_git!(root)
    workspace = workspace(root, ["a", "b"])
    command = command(root, "a")
    memo = LocalLock.new_table(:inspection)
    counters = :ets.new(:counts, [:set, :public])
    opts = [memo: memo, counters: counters]

    initial = ProjectState.snapshot(workspace, command, opts)
    assert initial.status == :ok
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 1

    :ets.insert(counters, [
      {:git_subprocesses, 0},
      {:inspector_subprocesses, 0},
      {:file_opens, 0},
      {:project_observations, 0}
    ])

    warm = ProjectState.snapshot(workspace, command, opts)
    assert warm.status == :ok
    assert ProjectState.task_hash(warm, :test) == ProjectState.task_hash(initial, :test)
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 0
    assert :ets.lookup_element(counters, :git_subprocesses, 2) == 2
    assert :ets.lookup_element(counters, :file_opens, 2) == 4
    assert :ets.lookup_element(counters, :project_observations, 2) == 2

    File.write!(Path.join(root, "b/lib/new.ex"), "# untracked dependency input")
    changed = ProjectState.snapshot(workspace, command, opts)
    assert changed.status == :ok
    refute ProjectState.task_hash(changed, :test) == ProjectState.task_hash(warm, :test)
  end

  @tag skip: @inspection_skip
  test "source edits preserve configuration while declared inputs invalidate it", %{root: root} do
    fixture(root, "a", [])
    fixture(root, "b", [])
    File.write!(Path.join(root, "a/selection"), "none")

    File.write!(Path.join(root, "a/mix.exs"), """
    defmodule A.MixProject do
      use Mix.Project
      def project do
        choice = File.read!("selection")
        if choice == "mutate", do: File.write!("lib/created_by_inspection.ex", "# new input")
        deps = if choice == "b", do: [{:b, path: "../b"}], else: []
        [app: :a, version: "1.0.0", deps: deps]
      end
    end
    """)

    Fixture.init_git!(root)
    workspace = workspace(root, ["a", "b"])
    effective = command(root, "a")
    counters = :ets.new(:projection_counts, [:set, :public])

    opts = [
      memo: LocalLock.new_table(:projection_memo),
      counters: counters,
      extra_config_inputs: %{"a" => ["selection"]}
    ]

    initial = ProjectState.snapshot(workspace, effective, opts)
    assert initial.status == :ok
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 1
    :ets.insert(counters, {:file_opens, 0})
    warm = ProjectState.snapshot(workspace, effective, opts)
    assert ProjectState.task_hash(warm, :test) == ProjectState.task_hash(initial, :test)

    File.write!(Path.join(root, "a/lib/value.ex"), "# changed source")
    changed = ProjectState.snapshot(workspace, effective, opts)
    refute ProjectState.task_hash(changed, :test) == ProjectState.task_hash(warm, :test)
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 1

    File.write!(Path.join(root, "a/selection"), "b")
    materialized = ProjectState.snapshot(workspace, effective, opts)
    assert materialized.status == :ok
    assert required_apps(materialized.inspection) == ["b"]
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 2

    File.write!(Path.join(root, "a/selection"), "mutate")
    materialized = ProjectState.snapshot(workspace, effective, opts)
    assert File.regular?(Path.join(root, "a/lib/created_by_inspection.ex"))
    assert materialized.status == :unknown
    assert :inspection_mutated_inputs in materialized.unknown_reasons
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 3
  end

  @tag skip: @inspection_skip
  test "declared ignored inputs cannot change during fresh Mix inspection", %{root: root} do
    fixture(root, "a", [])
    project = Path.join(root, "a")
    selection = Path.join(project, "selection")
    File.write!(selection, "stable")
    File.write!(Path.join(project, ".gitignore"), "selection\n")

    File.write!(Path.join(project, "mix.exs"), """
    defmodule A.MixProject do
      use Mix.Project
      def project do
        if File.read!("selection") == "mutate", do: File.write!("selection", "changed")
        [app: :a, version: "1.0.0"]
      end
    end
    """)

    Fixture.init_git!(root)
    workspace = workspace(root, ["a"])
    effective = command(root, "a")
    counters = :ets.new(:ignored_mutation_counts, [:set, :public])

    opts = [
      memo: LocalLock.new_table(:ignored_mutation_memo),
      counters: counters,
      extra_config_inputs: %{"a" => ["selection"]}
    ]

    initial = ProjectState.snapshot(workspace, effective, opts)
    assert initial.status == :ok, inspect(initial.unknown_reasons)
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 1

    File.write!(selection, "mutate")
    changed = ProjectState.snapshot(workspace, effective, opts)
    assert File.read!(selection) == "changed"
    assert changed.status == :unknown
    assert :inspection_mutated_inputs in changed.unknown_reasons
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 2
  end

  @tag skip: @inspection_skip
  test "new ignored formatter child configs invalidate a declared observation", %{root: root} do
    fixture(root, "a", [])
    project = Path.join(root, "a")
    File.write!(Path.join(project, ".formatter.exs"), ~s([subdirectories: ["lib/*"]]))
    File.write!(Path.join(project, ".gitignore"), "lib/ignored/\n")
    File.mkdir_p!(Path.join(project, "lib/initial"))
    File.write!(Path.join(project, "lib/initial/.formatter.exs"), "[]")
    Fixture.init_git!(root)

    workspace = workspace(root, ["a"])
    effective = command(root, "a")
    counters = :ets.new(:formatter_selection_counts, [:set, :public])

    opts = [
      memo: LocalLock.new_table(:formatter_selection_memo),
      counters: counters,
      extra_config_inputs: %{"a" => []}
    ]

    initial = ProjectState.snapshot(workspace, effective, opts)
    assert initial.status == :ok, inspect(initial.unknown_reasons)
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 1

    new_config = Path.join(project, "lib/ignored/.formatter.exs")
    File.mkdir_p!(Path.dirname(new_config))
    File.write!(new_config, "[]")
    changed = ProjectState.snapshot(workspace, effective, opts)
    assert changed.status == :ok, inspect(changed.unknown_reasons)
    assert new_config in changed.inspection["paths"]["config"]
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 2
  end

  @tag skip: @inspection_skip
  test "declared transitive configuration inputs invalidate consumer inspection",
       %{
         root: root
       } do
    fixture(root, "a", [{:b, path: "../b"}])
    fixture(root, "b", [])
    fixture(root, "c", [])

    File.write!(Path.join(root, "b/mix.exs"), """
    defmodule B.MixProject do
      use Mix.Project
      def project do
        deps =
          if File.read!(Path.join(__DIR__, "lib/value.ex")) =~ "include c",
            do: [{:c, path: "../c"}], else: []
        [app: :b, version: "1.0.0", deps: deps]
      end
    end
    """)

    workspace = workspace(root, ["a", "b", "c"])
    command = command(root, "a")
    counters = :ets.new(:materialization_counts, [:set, :public])

    opts = [
      memo: LocalLock.new_table(:materialization_memo),
      counters: counters,
      extra_config_inputs: %{"b" => ["lib/value.ex"]}
    ]

    initial = ProjectState.snapshot(workspace, command, opts)
    assert initial.status == :ok
    assert required_apps(initial.inspection) == ["b"]
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 1

    before_edit = ProjectState.snapshot(workspace, command, opts)
    assert before_edit.status == :ok
    File.write!(Path.join(root, "a/lib/value.ex"), "# ordinary source edit\n", [:append])
    source_edit = ProjectState.snapshot(workspace, command, opts)
    assert source_edit.status == :ok

    refute ProjectState.task_hash(source_edit, :test) ==
             ProjectState.task_hash(before_edit, :test)

    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 1

    File.write!(Path.join(root, "b/lib/value.ex"), "# include c\n", [:append])
    changed = ProjectState.snapshot(workspace, command, opts)
    assert changed.status == :ok
    assert required_apps(changed.inspection) == ["b", "c"]
    assert Path.join(root, "c") in changed.dependency_roots
    assert DependencyState.materialization(changed, command) == {:ok, :present}
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 2

    state = ProjectState.snapshot(workspace, command, opts)
    assert state.status == :ok, inspect(state.unknown_reasons)
    assert state.transitive_local_dependencies == ["b", "c"]
    assert is_binary(ProjectState.task_hash(state, :test))
  end

  @tag skip: @inspection_skip
  test "real inspection cannot hide a newly created project input behind an inventory", %{
    root: root
  } do
    fixture(root, "a", [],
      extra: "build_path: (File.write!(\"lib/new.ex\", \"# created by inspection\"); \"_build\"),"
    )

    Fixture.init_git!(root)
    state = ProjectState.snapshot(workspace(root, ["a"]), command(root, "a"))
    assert File.regular?(Path.join(root, "a/lib/new.ex"))
    assert state.status == :unknown
    assert :inspection_mutated_inputs in state.unknown_reasons
    assert is_nil(ProjectState.task_hash(state, :test))
  end

  @tag skip: @inspection_skip
  test "inspection cannot hide removal of an untracked input", %{root: root} do
    fixture(root, "a", [], extra: "build_path: (File.rm(\"lib/removed.ex\"); \"_build\"),")

    Fixture.init_git!(root)
    path = Path.join(root, "a/lib/removed.ex")
    File.write!(path, "# untracked input")
    state = ProjectState.snapshot(workspace(root, ["a"]), command(root, "a"))

    refute File.exists?(path)
    assert state.status == :unknown
    assert :inspection_mutated_inputs in state.unknown_reasons
    assert is_nil(ProjectState.task_hash(state, :test))
  end

  @tag skip: @inspection_skip
  test "inspection cannot hide mutation of a workspace invalidator", %{root: root} do
    fixture(root, "a", [],
      extra: "build_path: (File.write!(\"../selection\", \"new\"); \"_build\"),"
    )

    path = Path.join(root, "selection")
    File.write!(path, "old")

    state =
      ProjectState.snapshot(workspace(root, ["a"]), command(root, "a"),
        workspace_invalidators: [path]
      )

    assert File.read!(path) == "new"
    assert state.status == :unknown
    assert :inspection_mutated_inputs in state.unknown_reasons
    assert is_nil(ProjectState.task_hash(state, :test))
  end

  @tag skip: @inspection_skip
  test "resolved path roots include projects outside the selected workspace", %{root: root} do
    fixture(root, "workspace/a", [{:b, path: "../../external/b"}])
    fixture(root, "external/b", [{:c, path: "../c"}])
    fixture(root, "external/c", [])
    workspace = workspace(Path.join(root, "workspace"), ["a"])
    command = command(Path.join(root, "workspace"), "a")
    counters = :ets.new(:external_inspection_counts, [:set, :public])

    options = [
      memo: LocalLock.new_table(:external_inspections),
      counters: counters,
      extra_config_inputs: %{"a" => []}
    ]

    initial = ProjectState.snapshot(workspace, command, options)
    assert initial.status == :ok, inspect(initial.unknown_reasons)
    File.write!(Path.join(root, "external/c/lib/value.ex"), "# external change")
    later = ProjectState.snapshot(workspace, command, options)
    refute ProjectState.task_hash(initial, :compile) == ProjectState.task_hash(later, :compile)
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 1
  end

  @tag skip: @inspection_skip
  test "cycles and unresolved remote identity are unknown without fabricated hashes", %{
    root: root
  } do
    fixture(root, "a", [{:b, path: "../b"}])
    fixture(root, "b", [{:a, path: "../a"}])
    state = ProjectState.snapshot(workspace(root, ["a", "b"]), command(root, "a"))
    assert state.status == :unknown
    assert is_nil(ProjectState.task_hash(state, :test))
    assert :unknown_path_dependency_graph in state.unknown_reasons
    assert Enum.any?(state.unknown_reasons, &match?({:dependency_resolution, _reason}, &1))
  end

  @tag skip: @inspection_skip
  test "child-only literal locks reject executable AST and do not create parent atoms", %{
    root: root
  } do
    fixture(root, "a", [])
    atom_name = "blitz_unloaded_lock_#{System.unique_integer([:positive])}"
    assert_raise ArgumentError, fn -> String.to_existing_atom(atom_name) end

    File.write!(
      Path.join(root, "a/mix.lock"),
      "%{\"#{atom_name}\": {:git, \"https://example.invalid/repo\", \"deadbeef\", []}}"
    )

    assert {:ok, inspected} = MixInspector.inspect(command(root, "a"))
    assert inspected["lock"]["entries"][atom_name]
    assert_raise ArgumentError, fn -> String.to_existing_atom(atom_name) end
    marker = Path.join(root, "must-not-exist")
    File.write!(Path.join(root, "a/mix.lock"), "%{bad: File.write!(#{inspect(marker)}, \"bad\")}")
    assert {:unknown, _} = MixInspector.inspect(command(root, "a"))
    refute File.exists?(marker)
    File.write!(Path.join(root, "a/mix.lock"), "[]")
    assert {:unknown, _} = MixInspector.inspect(command(root, "a"))
  end

  @tag skip: @inspection_skip
  test "inspection does not execute run alias, application callback or runtime config", %{
    root: root
  } do
    fixture(root, "a", [],
      extra:
        "aliases: [run: fn _ -> raise \"alias invoked\" end], docs: fn -> raise \"docs invoked\" end,"
    )

    File.mkdir_p!(Path.join(root, "a/config"))
    File.write!(Path.join(root, "a/config/runtime.exs"), "raise \"runtime invoked\"")
    assert {:ok, inspected} = MixInspector.inspect(command(root, "a"))
    assert "run" in inspected["aliases"]
    assert "docs" in inspected["opaque_tasks"]
  end

  @tag skip: @inspection_skip
  test "metadata and dependency resolution share one consumer project evaluation", %{root: root} do
    fixture(root, "a", [{:b, path: "../b"}])
    fixture(root, "b", [])
    receipt = Path.join(root, "project-evaluations")
    lockfile = Path.join(root, "a/custom.lock")
    File.write!(lockfile, "%{}\n")

    File.write!(Path.join(root, "a/mix.exs"), """
    defmodule A.MixProject do
      use Mix.Project
      def project do
        File.write!(#{inspect(receipt)}, "evaluated\\n", [:append])
        [app: :a, version: "1.0.0", lockfile: "custom.lock", deps: [{:b, path: "../b"}]]
      end
    end
    """)

    assert {:ok, inspected} = MixInspector.inspect(command(root, "a"))
    assert required_apps(inspected) == ["b"]
    assert inspected["materialization"]["path_projects"]["status"] == "ok"
    assert inspected["paths"]["lock"] == lockfile
    assert inspected["lock"]["status"] == "ok"
    assert File.read!(receipt) == "evaluated\n"
    assert File.read!(lockfile) == "%{}\n"
  end

  @tag skip: @inspection_skip
  test "same project module names and dynamic env remain isolated from parent", %{root: root} do
    fixture(root, "a", [],
      module: "SameName",
      extra: "test_paths: [Atom.to_string(Mix.env()) <> \"_test\"],"
    )

    fixture(root, "b", [], module: "SameName")
    options = Code.compiler_options()
    assert {:ok, test_context} = MixInspector.inspect(command(root, "a", "test"))
    assert {:ok, prod_context} = MixInspector.inspect(command(root, "a", "prod"))
    assert {:ok, _} = MixInspector.inspect(command(root, "b"))
    assert test_context["context"]["env"] == "test"
    assert prod_context["context"]["env"] == "prod"
    assert test_context["paths"]["test"] != prod_context["paths"]["test"]
    assert Code.compiler_options() == options
  end

  test "materialization checks applicable entries rather than every lock key", %{root: root} do
    deps = Path.join(root, "remote")
    File.mkdir_p!(Path.join(deps, "test_dep"))

    state = %{
      acquisition_scope: %{
        root: root,
        env: "test",
        target: "host",
        deps_path: deps,
        lockfile: Path.join(root, "mix.lock")
      },
      inspection: %{
        "materialization" => %{
          "status" => "ok",
          "required" => [
            %{
              "app" => "test_dep",
              "kind" => "remote",
              "path" => Path.join(deps, "test_dep"),
              "locked" => true
            }
          ]
        }
      }
    }

    assert {:ok, :present} = DependencyState.materialization(state)
    File.rmdir!(Path.join(deps, "test_dep"))
    assert {:missing, [_]} = DependencyState.materialization(state)
    unknown = put_in(state.inspection["materialization"]["status"], "unknown")
    assert {:unknown, _} = DependencyState.materialization(unknown)
  end

  defp persist_inspection(store, memo, command, observation) do
    input = Hash.hash("test-inspection-input", :fixture)

    Store.with_owner(store, fn leased ->
      opts = [memo: memo, inspection_store: leased]

      assert :ok =
               MixInspector.cache_observation(command, observation, input, opts, :fresh)

      [{{:mix_inspection, slot}, {:ok, record}}] =
        :ets.match_object(memo, {{:mix_inspection, :_}, :_})

      assert {:ok, ^record} = Store.inspection(store, slot)
      {slot, record}
    end)
  end
end

defmodule Blitz.DependencyState2Test do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.DependencyFixture
  alias Blitz.LocalLock
  alias Blitz.MixWorkspace.Acquisition
  alias Blitz.MixWorkspace.DependencyState
  alias Blitz.MixWorkspace.MixInspector
  alias Blitz.MixWorkspace.ProjectState
  alias Blitz.TestState.Hash
  alias Blitz.TestState.Probe
  alias Blitz.Command
  alias Blitz.TestSupport.Fixture

  @inspection_skip if Blitz.ProcessExecution.supported?(),
                     do: false,
                     else: "bounded child cleanup is unavailable"

  setup do
    %{root: Fixture.temporary!("dependencies")}
  end

  test "companion mismatch and arbitrary Mix wrappers are unknown", %{root: root} do
    wrapper = Path.join(root, "mix")
    File.write!(wrapper, "#!/bin/sh\nexit 0\n")
    File.chmod!(wrapper, 0o755)
    assert {:unknown, _} = MixInspector.inspect(%{command(root, ".") | command: wrapper})
  end

  @tag skip: @inspection_skip
  test "inspector bootstrap uses built code or the same source on another runtime", %{root: root} do
    fixture(root, "a", [])
    effective = command(root, "a")
    assert {:ok, pair} = MixInspector.toolchain(effective)

    directory = Path.expand("../../lib/blitz/mix_workspace", __DIR__)
    source = File.read!(Path.join(directory, "isolated_inspector.ex"))

    compiled =
      bootstrap_inspection(effective, pair, %{
        runtime: pair.inspector_runtime,
        beam: pair.inspector_beam,
        source: "raise \"matching runtime must use compiled inspector\""
      })

    from_source =
      bootstrap_inspection(effective, pair, %{
        runtime: Map.put(pair.inspector_runtime, "elixir", "different"),
        beam: "invalid beam",
        source: source
      })

    assert compiled == from_source
  end

  defp bootstrap_inspection(command, pair, artifact) do
    Probe.with_temp(fn directory ->
      script = Path.join(directory, "inspector.exs")
      source_script = Path.expand("../../lib/blitz/mix_workspace/inspector.exs", __DIR__)
      File.cp!(source_script, script)
      File.write!(Path.join(directory, "isolated_inspector.ex"), artifact.source)
      pair = %{pair | inspector_runtime: artifact.runtime, inspector_beam: artifact.beam}

      request = %{
        "schema" => "blitz-mix-inspection-v2-config",
        "args" => MixInspector.configuration_args(command),
        "mix_env" => Map.new(command.env)["MIX_ENV"],
        "mix_target" => Map.new(command.env)["MIX_TARGET"],
        "acquisition" => false,
        "only" => nil,
        "resolution_lockfile" => nil
      }

      response = Path.join(directory, "response.json")

      File.write!(
        response <> ".request",
        JSON.encode!(
          Map.merge(request, %{
            "request_id" => "bootstrap-test",
            "inspector_runtime" => artifact.runtime
          })
        )
      )

      File.write!(response <> ".beam", artifact.beam, [:binary])

      child =
        Command.new(%{
          id: "bootstrap",
          command: pair.elixir,
          args: [script, "--", response],
          cd: command.cd,
          env: command.env
        })

      assert {:ok, _} = Probe.execute(child)
      assert {:ok, bytes} = Probe.read(response, 8 * 1024 * 1024)
      assert {:ok, decoded} = MixInspector.decode_response(bytes, command.cd)

      decoded
    end)
  end

  @tag skip: @inspection_skip
  test "response and cleanup transport supports paths with spaces", %{root: root} do
    fixture(root, "with space", [])
    assert {:ok, data} = MixInspector.inspect(command(root, "with space"))
    assert data["schema"] == "blitz-mix-inspection-v2-config"

    assert {:unknown, :probe_response_too_large_or_not_regular} =
             Probe.with_temp(fn dir ->
               path = Path.join(dir, "large")
               File.write!(path, :binary.copy(<<0>>, 9 * 1024 * 1024))
               Probe.read(path)
             end)
  end

  @tag skip: @inspection_skip
  test "known no-dependency project needs neither lock nor deps directory", %{root: root} do
    fixture(root, "a", [])
    state = ProjectState.snapshot(workspace(root, ["a"]), command(root, "a"))
    assert {:ok, :present} = DependencyState.materialization(state)
    refute File.dir?(Path.join(root, "a/deps"))
    assert Hash.valid?(ProjectState.task_hash(state, :deps_get))
  end

  @tag skip: @inspection_skip
  test "only and target restrictions use the complete reachable Hex lock closure", %{root: root} do
    fixture(root, "a", [
      {:test_dep, "~> 1.0", only: :test},
      {:prod_dep, "~> 1.0", only: :prod},
      {:board_dep, "~> 1.0", only: :test, targets: :board}
    ])

    lock = %{
      test_dep:
        hex_lock(:test_dep, [
          {:transitive, "~> 1.0", [hex: :transitive, repo: "hexpm", optional: false]}
        ]),
      prod_dep: hex_lock(:prod_dep, []),
      board_dep: hex_lock(:board_dep, []),
      transitive: hex_lock(:transitive, []),
      unrelated: hex_lock(:unrelated, [])
    }

    File.write!(Path.join(root, "a/mix.lock"), inspect(lock, limit: :infinity))
    fixture(root, "b", [])
    command = %{command(root, "a") | args: ["deps.get", "--only=test"]}
    prod = %{command | args: ["deps.get", "--only", "prod"]}
    board = %{command | env: command.env ++ [{"MIX_TARGET", "board"}]} |> Command.new()
    independent = command(root, "b")

    requests = [
      {command, ["test_dep", "transitive"]},
      {independent, []},
      {prod, ["prod_dep"]},
      {board, ["board_dep", "test_dep", "transitive"]},
      {independent, []}
    ]

    for order <- [requests, Enum.reverse(requests)] do
      table = LocalLock.new_table(:hex_session)
      opts = [counters: table, inherited_env: System.get_env()]

      try do
        for {effective, expected} <- order do
          assert {:ok, scope} = MixInspector.inspect(effective, opts)
          assert scope["paths"]["mix"] == Path.join(effective.cd, "mix.exs")
          assert scope["materialization"]["status"] == "ok", inspect(scope["materialization"])
          assert required_apps(scope) == expected
        end

        assert :ets.lookup_element(table, :inspector_subprocesses, 2) == length(order)
      after
        LocalLock.delete_table(table)
      end
    end
  end

  test "materialization cannot reuse a different acquisition restriction", %{root: root} do
    scope = scope(root, acquisition?: true, only: "test")

    state = %{
      acquisition_scope: scope,
      inspection: %{"materialization" => %{"status" => "ok", "required" => []}}
    }

    command = %{command(root, ".") | args: ["deps.get", "--only", "prod"]}

    assert {:unknown, :changed_acquisition_restriction} =
             DependencyState.materialization(state, command)

    downstream = %{acquisition_scope: scope(root)}

    assert {:error, _} =
             DependencyState.compatible_scopes?(downstream, %{
               acquisition_scope: %{scope | only: "prod"}
             })

    assert :ok = DependencyState.compatible_scopes?(downstream, %{acquisition_scope: scope})

    assert {:error, _} =
             DependencyState.compatible_scopes?(downstream, %{
               acquisition_scope: %{scope | target: "board"}
             })
  end

  test "unknown applicability never fabricates a missing inapplicable dependency", %{root: root} do
    state = %{
      acquisition_scope: scope(root),
      inspection: %{
        "context" => %{"env" => "test", "target" => "host"},
        "declarations" => [
          %{"app" => "production", "kind" => "hex", "only" => ["prod"], "targets" => nil}
        ],
        "lock" => %{"status" => "missing"},
        "paths" => %{"deps" => Path.join(root, "missing")},
        "materialization" => %{
          "status" => "unknown",
          "reason" => "unknown transitive applicability"
        }
      }
    }

    refute DependencyState.known_prerequisite_missing?(state)
    assert {:unknown, _} = DependencyState.materialization(state)

    applicable =
      put_in(state.inspection["declarations"], [
        %{"app" => "testing", "kind" => "hex", "only" => ["test"], "targets" => ["host"]}
      ])

    assert DependencyState.known_prerequisite_missing?(applicable)
  end

  test "preflight evaluates explicit env callback once and rejects conflicting scope", %{
    root: root
  } do
    fixture(root, "a", [])
    parent = self()

    workspace =
      Blitz.MixWorkspace.load!(
        root: root,
        projects: ["a"],
        tasks: [
          test: [args: ["test"], mix_env: "test"],
          deps_get: [
            args: ["deps.get"],
            env: fn _context ->
              send(parent, :dependency_env_evaluated)
              [{"MIX_DEPS_PATH", Path.join(root, "wrong")}]
            end
          ]
        ]
      )

    dependent = Blitz.MixWorkspace.command(workspace, "a", :test)
    state = %{acquisition_scope: scope(Path.join(root, "a")), aliases: []}

    assert_raise Mix.Error, ~r/conflicts/, fn ->
      Acquisition.build!(workspace, dependent, state)
    end

    assert_receive :dependency_env_evaluated
    refute_received :dependency_env_evaluated
  end
end

defmodule Blitz.DependencyState3Test do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.DependencyFixture
  alias Blitz.LocalLock
  alias Blitz.MixWorkspace.MixInspector
  alias Blitz.MixWorkspace.ProjectState
  alias Blitz.TestState.FileFingerprint
  alias Blitz.Command
  alias Blitz.TestSupport.Fixture

  @inspection_skip if Blitz.ProcessExecution.supported?(),
                     do: false,
                     else: "bounded child cleanup is unavailable"

  setup do
    %{root: Fixture.temporary!("dependencies")}
  end

  @tag skip: @inspection_skip
  test "custom ignored lock is a memo input and malformed replacement is unknown", %{root: root} do
    fixture(root, "a", [], extra: "lockfile: \"private.lock\",")
    path = Path.join(root, "a")
    File.write!(Path.join(path, "private.lock"), "%{}\n")
    File.write!(Path.join(path, ".gitignore"), "private.lock\n")
    git!(path, ["init"])
    git!(path, ["config", "user.email", "fixture@example.invalid"])
    git!(path, ["config", "user.name", "Fixture"])
    git!(path, ["add", "."])
    git!(path, ["commit", "-m", "fixture"])
    memo = LocalLock.new_table(:inspection_fixture)
    options = [memo: memo, counters: memo]
    workspace = workspace(root, ["a"])
    original = ProjectState.snapshot(workspace, command(root, "a"), options)
    assert original.status == :ok
    assert :ets.lookup_element(memo, :inspector_subprocesses, 2) == 1
    unchanged = ProjectState.snapshot(workspace, command(root, "a"), options)
    assert unchanged.project_state_hash == original.project_state_hash
    assert :ets.lookup_element(memo, :inspector_subprocesses, 2) == 1
    File.write!(Path.join(path, "private.lock"), "%{}\n# different bytes\n")
    changed = ProjectState.snapshot(workspace, command(root, "a"), options)
    refute changed.project_state_hash == original.project_state_hash
    File.write!(Path.join(path, "private.lock"), "%{bad: raise(\"must not evaluate\")}")
    assert ProjectState.snapshot(workspace, command(root, "a"), options).status == :unknown
  end

  test "only dispatched inspection requires a full before-inventory identity", %{root: root} do
    fixture(root, "a", [])

    config = workspace(root, ["a"])
    cmd = command(root, "a")
    parent = self()

    inspector = fn _command, opts ->
      send(parent, {:dispatch_identity, opts[:inspection_before]})
      {:unknown, :diagnostic_inspection}
    end

    ProjectState.snapshot(config, cmd, inspector: inspector)
    assert_received {:dispatch_identity, nil}

    ProjectState.snapshot(config, cmd,
      inspector: inspector,
      dispatch_inspection?: true
    )

    assert_received {:dispatch_identity, before}
    assert Blitz.TestState.Hash.valid?(before)

    File.write!(Path.join(root, "a/new_input.txt"), "changed inventory")

    ProjectState.snapshot(config, cmd,
      inspector: inspector,
      dispatch_inspection?: true
    )

    assert_received {:dispatch_identity, current}
    assert Blitz.TestState.Hash.valid?(current)
    refute current == before
  end

  test "insufficient or unknown planning headroom never launches an unaccounted inspector", %{
    root: root
  } do
    fixture(root, "a", [])
    parent = self()

    inspector = fn _command, _opts ->
      send(parent, :inspector_started)
      {:unknown, :unexpected}
    end

    capacity = %{
      cpu_millicpus: 1000,
      initial_sample: %{status: :ok, headroom_mib: 128},
      explicit_memory_mib: nil,
      usable_physical_memory_mib: 2048
    }

    for budget <- [
          capacity,
          %{capacity | initial_sample: %{status: :unknown}, explicit_memory_mib: 1024},
          %{
            capacity
            | initial_sample: %{status: :ok, headroom_mib: 1024},
              explicit_memory_mib: 128
          },
          %{
            capacity
            | initial_sample: %{status: :ok, headroom_mib: 1024},
              usable_physical_memory_mib: 128
          }
        ] do
      states =
        ProjectState.snapshot_all(workspace(root, ["a"]),
          commands: %{"a" => command(root, "a")},
          planning_capacity: budget,
          inspector: inspector
        )

      assert states["a"].status == :unknown
      refute_received :inspector_started
    end
  end

  @tag skip: @inspection_skip
  test "runtime context is visible and task argv is not configuration", %{root: root} do
    fixture(root, "a", [])

    File.write!(Path.join(root, "a/mix.exs"), """
    defmodule Dynamic.MixProject do
      use Mix.Project
      def project, do: [app: :a, version: "1.0.0", deps: [],
        test_paths: [Atom.to_string(Mix.env()) <> "_" <> Atom.to_string(Mix.target()) <> "_" <> if(System.argv() == [], do: "config", else: "task")]]
    end
    """)

    command =
      %{command(root, "a") | env: command(root, "a").env ++ [{"MIX_TARGET", "board"}]}
      |> Command.new()

    assert {:ok, data} = MixInspector.inspect(command)
    assert data["paths"]["test"] == [Path.join(root, "a/test_board_config")]
  end

  @tag skip: @inspection_skip
  test "ignored formatter, Credo and config companions remain current inputs", %{root: root} do
    fixture(root, "a", [])
    directory = Path.join(root, "a")
    File.mkdir_p!(Path.join(directory, "config"))

    files = [
      {".formatter.exs", "[inputs: [\"lib/**/*.ex\"]]\n", :format},
      {".credo.exs", "%{configs: []}\n", :credo},
      {"config/test.exs", "import Config\n", :test},
      {"config/runtime.exs", "raise \"must not execute\"\n", :compile},
      {"custom.formatter.exs", "[inputs: [\"lib/**/*.ex\"]]\n", :format}
    ]

    Enum.each(files, fn {path, contents, _task} ->
      File.write!(Path.join(directory, path), contents)
    end)

    File.write!(Path.join(directory, ".gitignore"), Enum.map_join(files, "\n", &elem(&1, 0)))
    git!(directory, ["init"])
    git!(directory, ["add", "."])
    memo = LocalLock.new_table(:ignored_configuration)
    workspace = workspace(root, ["a"])

    Enum.each(files, fn {path, contents, task} ->
      args =
        if path == "custom.formatter.exs",
          do: ["format", "--check-formatted", "--dot-formatter", path],
          else: [Atom.to_string(task)]

      effective = %{command(root, "a") | args: args}
      before = ProjectState.snapshot(workspace, effective, memo: memo)
      assert before.status == :ok
      File.write!(Path.join(directory, path), contents <> "# changed input\n")
      after_change = ProjectState.snapshot(workspace, effective, memo: memo)
      assert after_change.status == :ok
      refute ProjectState.task_hash(before, task) == ProjectState.task_hash(after_change, task)
    end)
  end

  test "initial file planning reaches but never exceeds its bounded pool", %{root: root} do
    projects = Enum.map(1..4, &"project_#{&1}")
    Enum.each(projects, &fixture(root, &1, []))
    workspace = workspace(root, projects)

    for {capacity, slots} <- [
          {%{cpu_millicpus: 1000, initial_sample: %{status: :ok, headroom_mib: 2048}}, 1},
          {%{cpu_millicpus: 8000, initial_sample: %{status: :ok, headroom_mib: 256}}, 2},
          {%{cpu_millicpus: 8000, initial_sample: %{status: :unknown}}, 1}
        ] do
      expected = min(System.schedulers_online(), slots)
      parent = self()
      counters = :ets.new(:planning_overlap, [:set, :public])
      :ets.insert(counters, {:active, 0})

      snapshot = fn project, id, options ->
        active = :ets.update_counter(counters, :active, 1)
        :ets.insert(counters, {{:peak_observation, project}, active})
        send(parent, {:file_snapshot_started, self(), project})

        receive do
          :release_snapshot -> :ok
        end

        result = FileFingerprint.project(project, id, options)
        :ets.update_counter(counters, :active, -1)
        result
      end

      task =
        Task.async(fn ->
          commands = Map.new(projects, &{&1, command(root, &1)})

          ProjectState.snapshot_all(workspace,
            commands: commands,
            planning_capacity: capacity,
            file_snapshot: snapshot,
            inspector: fn _command, _opts -> {:unknown, :fixture_no_inspection} end
          )
        end)

      release_snapshots(length(projects), expected)
      states = Task.await(task, 30_000)
      assert Enum.sort(Map.keys(states)) == projects
      assert Enum.all?(states, fn {_id, state} -> state.status == :unknown end)
      observations = for {{:peak_observation, _root}, value} <- :ets.tab2list(counters), do: value
      assert length(observations) == length(projects)
      assert Enum.max(observations) == expected
      assert :ets.lookup_element(counters, :active, 2) == 0
      :ets.delete(counters)
    end
  end

  test "malformed inspector protocol never supplies known identity", %{root: root} do
    for bytes <- [
          "not json",
          "[]",
          "null",
          "{}",
          JSON.encode!(%{"schema" => "blitz-mix-inspection-v2-config", "status" => "ok"}),
          JSON.encode!(%{
            "schema" => "blitz-mix-inspection-v2-config",
            "status" => "unknown",
            "reason" => 7
          })
        ] do
      assert {:unknown, _reason} = MixInspector.decode_response(bytes, root)
    end

    assert {:unknown, :probe_response_too_large} =
             MixInspector.decode_response(:binary.copy(" ", 8 * 1024 * 1024 + 1), root)
  end

  test "initial selected roots do not stream unrelated workspace projects", %{root: root} do
    fixture(root, "a", [])
    fixture(root, "b", [])
    parent = self()

    snapshot = fn directory, id, opts ->
      send(parent, {:selected_seed, Path.basename(directory)})
      FileFingerprint.project(directory, id, opts)
    end

    states =
      ProjectState.snapshot_all(workspace(root, ["a", "b"]),
        commands: %{"a" => command(root, "a")},
        file_snapshot: snapshot,
        inspector: fn _command, _opts -> {:unknown, :fixture_no_inspection} end
      )

    assert Map.keys(states) == ["a"]
    assert_received {:selected_seed, "a"}
    refute_received {:selected_seed, "b"}
  end
end

defmodule Blitz.DependencyState4Test do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.DependencyFixture
  alias Blitz.LocalLock
  alias Blitz.MixWorkspace.MixInspector
  alias Blitz.MixWorkspace.ProjectState
  alias Blitz.TestState.Probe
  alias Blitz.TestSupport.Fixture

  @inspection_skip if Blitz.ProcessExecution.supported?(),
                     do: false,
                     else: "bounded child cleanup is unavailable"

  setup do
    %{root: Fixture.temporary!("dependencies")}
  end

  @tag skip: @inspection_skip
  test "bounded protocol capture preserves bytes, rejects overflow and distinguishes exits", %{
    root: root
  } do
    args = ["-c", "printf 'a\\000b\\n'"]
    assert {:ok, <<97, 0, 98, 10>>} = Probe.capture("sh", args, root, limit: 4)

    assert {:unknown, :probe_response_too_large} =
             Probe.capture("sh", ["-c", "printf abcd; sleep 30"], root,
               limit: 3,
               timeout: 2_000
             )

    assert {:unknown, {:probe_exit, :exit, 124}} =
             Probe.capture("sh", ["-c", "exit 124"], root)

    assert {:unknown, {:probe_exit, :timeout, nil}} =
             Probe.capture("sh", ["-c", "sleep 30"], root, timeout: 100)
  end

  @tag skip: @inspection_skip
  test "a reply cannot satisfy a different inspection guard for the same slot", %{root: root} do
    fixture(root, "a", [])
    command = command(root, "a")
    memo = LocalLock.new_table(:inspection_replies)
    opts = [dispatch_inspection?: true, defer_cache: true, memo: memo, input_hash: "config"]

    request = fn before ->
      MixInspector.observe(command, Keyword.put(opts, :inspection_before, before))
    end

    assert {:inspection_required, first} = catch_throw(request.("before"))
    assert {:inspection_required, %{identity: identity}} = catch_throw(request.("before"))
    assert identity == first.identity

    assert {:ok, observation} = MixInspector.execute_request(first)
    :ets.insert(memo, {{:inspection_reply, identity}, {:ok, observation}, first.root})
    assert {:ok, ^observation, :fresh} = request.("before")

    assert {:inspection_required, second} = catch_throw(request.("changed"))
    {slot, key, "before"} = first.identity
    assert {^slot, ^key, "changed"} = second.identity

    Process.put(:blitz_resumed_inspections, %{slot => true})
    assert {:unknown, :inspection_inputs_changed} = request.("changed")
  end

  @tag skip: @inspection_skip
  @tag timeout: 30_000
  test "inspector deadline is reported and probe protocol directories are cleaned", %{root: root} do
    fixture(root, "a", [])
    File.write!(Path.join(root, "a/mix.exs"), "receive do\n  :never -> :ok\nend\n")

    assert {:unknown, {:probe_exit, :timeout, nil}} =
             MixInspector.inspect(command(root, "a"), inspector_timeout: 150)

    assert {:unknown, {:probe_exit, :timeout, nil}} =
             Probe.with_temp(fn directory ->
               send(self(), {:probe_directory, directory})
               command = Blitz.command(id: "probe", command: "sh", args: ["-c", "sleep 30"])
               Probe.execute(command, timeout: 100)
             end)

    assert_received {:probe_directory, directory}
    refute File.exists?(directory)
  end

  test "private probe registry supports normal cleanup and owner cancellation" do
    parent = self()

    for disposition <- [:finish, :cancel] do
      registry = :ets.new(:private_probe_registry, [:set, :public])

      {owner, owner_ref} =
        spawn_monitor(fn ->
          Process.put(
            {Blitz.ProcessExecution, :cleanup_context},
            %{coordinator: nil, registry: registry}
          )

          Probe.with_temp(fn directory ->
            send(parent, {:private_probe_directory, self(), directory})

            receive do
              :finish -> :ok
            end
          end)
        end)

      try do
        assert_receive {:private_probe_directory, ^owner, directory}, 30_000
        assert File.dir?(directory)

        assert [{guardian, registered, {:guard, ^owner}}] =
                 :ets.tab2list(registry)

        assert guardian == registered
        guard_ref = Process.monitor(guardian)

        case disposition do
          :finish -> send(owner, :finish)
          :cancel -> Process.exit(owner, :kill)
        end

        assert_receive {:DOWN, ^owner_ref, :process, ^owner, _reason}, 30_000
        assert_receive {:DOWN, ^guard_ref, :process, ^guardian, :normal}, 30_000
        refute File.exists?(directory)
      after
        if Process.alive?(owner), do: Process.exit(owner, :kill)
        :ets.delete(registry)
      end
    end
  end

  test "canceling an observation owner also removes its guarded directory" do
    parent = self()

    owner =
      spawn(fn ->
        Probe.with_temp(fn directory ->
          {:monitored_by, guardians} = Process.info(self(), :monitored_by)
          [guardian] = Enum.reject(guardians, &(&1 == parent))
          send(parent, {:guarded_directory, directory, guardian})

          receive do
            :never -> :ok
          end
        end)
      end)

    try do
      assert_receive {:guarded_directory, directory, guardian}, 30_000
      assert File.dir?(directory)
      monitor = Process.monitor(guardian)
      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^guardian, :normal}, 30_000
      refute File.exists?(directory)
    after
      if Process.alive?(owner), do: Process.exit(owner, :kill)
    end
  end

  @tag skip: @inspection_skip
  test "fresh inspection rereads consumer files and streams each shared path root once", %{
    root: root
  } do
    fixture(root, "a", [{:b, path: "../b"}, {:d, path: "../d"}])
    fixture(root, "b", [{:c, path: "../c"}])
    fixture(root, "d", [{:c, path: "../c"}])
    fixture(root, "c", [])
    counters = :ets.new(:diamond_observation, [:set, :public])

    state =
      ProjectState.snapshot(workspace(root, ["a", "b", "c", "d"]), command(root, "a"),
        counters: counters
      )

    assert state.status == :ok, inspect(state.unknown_reasons)
    assert state.transitive_local_dependencies == ["b", "c", "d"]
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 1
    # Two consumer files before and after evaluation, plus two files in
    # each of the three selected path roots. No transitive root is reread.
    assert :ets.lookup_element(counters, :file_opens, 2) == 10
    assert :ets.lookup_element(counters, :inspector_process_ms, 2) > 0

    states =
      ProjectState.snapshot_all(workspace(root, ["a", "b", "c", "d"]),
        commands: %{"a" => command(root, "a"), "c" => command(root, "c")}
      )

    for key <- [
          :dependency_hash,
          :dependency_declaration_hash,
          :declaration_stability_hash,
          :project_state_hash,
          :dependency_roots
        ] do
      assert states["a"][key] == state[key]
    end

    assert states["c"].dependency_roots == [states["c"].root]
    assert states["c"].status == :ok
  end

  @tag skip: @inspection_skip
  test "dependency identity follows scoped env and actual selected paths", %{
    root: root
  } do
    fixture(root, "a", [{:b, path: "../b", env: :prod, system_env: [{"BLITZ_VARIANT", "chosen"}]}])

    Enum.each(["b", "c", "d"], &fixture(root, &1, []))
    directory = Path.join(root, "b")
    File.mkdir_p!(Path.join(directory, "private"))
    File.write!(Path.join(directory, "private/choice.exs"), "c")
    File.write!(Path.join(directory, ".gitignore"), "private/\nprivate.lock\n")
    File.write!(Path.join(directory, "private.lock"), "%{}\n")

    File.write!(Path.join(directory, "mix.exs"), ~S"""
    defmodule B.MixProject do
      use Mix.Project
      def project do
        selected =
          if Mix.env() == :prod and System.get_env("MIX_ENV") == "test" and
               System.argv() == [] and System.get_env("BLITZ_VARIANT") == "chosen" and
               File.read!("private/choice.exs") == "c" do
            [{:c, path: "../c"}]
          else
            [{:d, path: "../d"}]
          end

        [app: :b, version: "1.0.0", config_path: "private/choice.exs",
         lockfile: "private.lock", deps: selected]
      end
    end
    """)

    Fixture.init_git!(root)
    workspace = workspace(root, ["a", "b", "c", "d"])
    effective = command(root, "a")
    counters = :ets.new(:consumer_context_counts, [:set, :public])
    opts = [memo: LocalLock.new_table(:consumer_context_memo), counters: counters]

    original = ProjectState.snapshot(workspace, effective, opts)
    assert original.status == :ok, inspect(original.unknown_reasons)
    assert original.transitive_local_dependencies == ["b", "c"]
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 1
    assert ProjectState.task_hash(original, :test)

    projects = original.inspection["materialization"]["path_projects"]["projects"]
    child = Enum.find(projects, &(&1["app"] == "b"))
    assert child["context"]["env"] == "prod"
    assert child["paths"]["lock"] == Path.join(directory, "private.lock")

    # A structurally incomplete graph is not a usable inspection response.
    incomplete = put_in(original.inspection, ["materialization", "path_projects", "projects"], [])

    assert {:unknown, :invalid_inspector_schema} =
             MixInspector.decode_response(JSON.encode!(incomplete), effective.cd)

    File.write!(Path.join(directory, "private/choice.exs"), "d")
    changed = ProjectState.snapshot(workspace, effective, opts)
    assert changed.status == :ok, inspect(changed.unknown_reasons)
    assert changed.transitive_local_dependencies == ["b", "d"]
    assert :ets.lookup_element(counters, :inspector_subprocesses, 2) == 2
    refute ProjectState.task_hash(original, :test) == ProjectState.task_hash(changed, :test)

    File.write!(Path.join(directory, "private.lock"), "%{bad: raise(\"must not evaluate\")}")
    unknown = ProjectState.snapshot(workspace, effective, opts)
    assert unknown.status == :unknown
    assert is_nil(ProjectState.task_hash(unknown, :test))
  end

  @tag skip: @inspection_skip
  test "path project evaluation that changes its mixfile cannot authorize reuse", %{root: root} do
    fixture(root, "a", [{:b, path: "../b"}])

    fixture(root, "b", [],
      extra: "build_path: (File.write!(\"mix.exs\", \"# changed\\n\", [:append]); \"_build\"),"
    )

    state = ProjectState.snapshot(workspace(root, ["a", "b"]), command(root, "a"))
    assert File.read!(Path.join(root, "b/mix.exs")) =~ "# changed"
    assert state.status == :unknown
    assert is_nil(ProjectState.task_hash(state, :test))
  end

  @tag skip: @inspection_skip
  test "formatter declared ignored globs are fresh while outside and dynamic config are opaque",
       %{root: root} do
    fixture(root, "a", [])
    fixture(root, "outside", [])
    directory = Path.join(root, "a")
    File.write!(Path.join(directory, ".formatter.exs"), "[inputs: [\"lib/**/*.ex\"]]\n")
    File.write!(Path.join(directory, ".gitignore"), "lib/ignored*.ex\n")
    git!(directory, ["init"])
    git!(directory, ["add", "."])
    memo = LocalLock.new_table(:formatter_patterns)
    workspace = workspace(root, ["a"])
    effective = %{command(root, "a") | args: ["format", "--check-formatted"]}
    original = ProjectState.snapshot(workspace, effective, memo: memo)
    assert original.status == :ok
    refute "format" in original.opaque_tasks

    File.write!(
      Path.join(directory, "lib/ignored_new.ex"),
      "# newly selected despite Git ignore\n"
    )

    changed = ProjectState.snapshot(workspace, effective, memo: memo)
    refute ProjectState.task_hash(original, :format) == ProjectState.task_hash(changed, :format)

    File.write!(
      Path.join(directory, ".formatter.exs"),
      "[inputs: [\"../outside/lib/**/*.ex\"]]\n"
    )

    assert "format" in ProjectState.snapshot(workspace, effective).opaque_tasks

    File.write!(
      Path.join(directory, ".formatter.exs"),
      "[inputs: File.read!(\"outside-inputs\")]\n"
    )

    assert "format" in ProjectState.snapshot(workspace, effective).opaque_tasks
  end

  @tag skip: @inspection_skip
  test "literal Credo aliases, regexes and required ignored checks retain complete inputs", %{
    root: root
  } do
    fixture(root, "a", [])
    directory = Path.join(root, "a")
    File.mkdir_p!(Path.join(directory, "custom"))
    File.mkdir_p!(Path.join(directory, "checks"))

    File.write!(Path.join(directory, ".credo.exs"), """
    %{configs: [%{name: "default", files: %{included: ["lib/", "custom/**/*.ex"], excluded: [~r/ignored_fixture/]},
      requires: ["checks/**/*.exs"], checks: [{Credo.Check.Readability.ModuleDoc, false}]}]}
    """)

    File.write!(Path.join(directory, ".gitignore"), "custom/\nchecks/\n")
    git!(directory, ["init"])
    git!(directory, ["add", "."])
    memo = LocalLock.new_table(:credo_patterns)
    workspace = workspace(root, ["a"])
    effective = %{command(root, "a") | args: ["credo", "--strict"]}
    original = ProjectState.snapshot(workspace, effective, memo: memo)
    assert original.status == :ok
    refute "credo" in original.opaque_tasks
    File.write!(Path.join(directory, "custom/ignored_new.ex"), "# new Credo input\n")
    changed = ProjectState.snapshot(workspace, effective, memo: memo)
    assert changed.status == :ok
    refute ProjectState.task_hash(original, :credo) == ProjectState.task_hash(changed, :credo)
    File.write!(Path.join(directory, "checks/ignored_check.exs"), "# required custom check\n")
    with_check = ProjectState.snapshot(workspace, effective, memo: memo)
    refute ProjectState.task_hash(changed, :credo) == ProjectState.task_hash(with_check, :credo)

    File.write!(
      Path.join(directory, ".credo.exs"),
      "%{configs: [%{files: %{included: [\"../outside/**/*.ex\"]}}]}"
    )

    assert "credo" in ProjectState.snapshot(workspace, effective).opaque_tasks

    File.write!(
      Path.join(directory, ".credo.exs"),
      "%{configs: [%{files: %{included: File.read!(\"inputs\")}}]}"
    )

    assert "credo" in ProjectState.snapshot(workspace, effective).opaque_tasks

    File.write!(
      Path.join(directory, ".credo.exs"),
      "%{configs: [%{requires: [\"../outside/check.exs\"]}]}"
    )

    assert "credo" in ProjectState.snapshot(workspace, effective).opaque_tasks
  end

  test "unset Mix environment cannot reuse an assumed direct-inspector context", %{root: root} do
    fixture(root, "a", [])
    command = %{command(root, "a") | env: [{"MIX_ENV", nil}]}
    assert {:unknown, :unresolved_mix_cli_environment} = MixInspector.inspect(command)
  end

  @tag skip: @inspection_skip
  test "project CLI target preferences need an explicit target for direct inspection", %{
    root: root
  } do
    fixture(root, "a", [])

    File.write!(Path.join(root, "a/mix.exs"), """
    defmodule PreferredTarget.MixProject do
      use Mix.Project
      def project, do: [app: :a, version: "1.0.0", deps: []]
      def cli, do: [preferred_targets: [test: :board]]
    end
    """)

    command = command(root, "a")

    assert {:unknown, {:mix_inspection, "unresolved_project_cli_target"}} =
             MixInspector.inspect(command)

    assert {:ok, inspected} =
             MixInspector.inspect(%{command | env: command.env ++ [{"MIX_TARGET", "board"}]})

    assert inspected["context"]["target"] == "board"
  end
end
