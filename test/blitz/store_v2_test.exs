defmodule Blitz.TestState.StoreV2Test do
  use ExUnit.Case, async: true

  alias Blitz.OutputBuffer
  alias Blitz.TestState.{Hash, Json, Store}
  alias Blitz.TestSupport.Fixture

  setup do
    root = Fixture.temporary!("store-v2")
    {:ok, root: root, store: Store.new(root)}
  end

  test "new and read-only lookup never create state, and explicit stores use v2", %{
    root: root,
    store: store
  } do
    assert store.root == Path.join([root, ".blitz", "test_state_v2"])
    refute Store.covered?(store, identity())
    refute File.exists?(store.root)

    explicit = Path.join(root, "historical")
    File.mkdir_p!(explicit)
    legacy = Path.join(explicit, "results.ndjson")
    File.write!(legacy, "v1 must remain untouched\n")
    shared = Store.new(root, store_dir: explicit)
    assert shared.root == Path.join(explicit, "v2")
    Store.with_lease(shared, fn leased -> Store.record!(leased, passed()) end)
    assert File.read!(legacy) == "v1 must remain untouched\n"
    assert Store.covered?(shared, identity())
    refute File.exists?(Path.join(shared.root, "results.ndjson"))
    refute File.exists?(Path.join(shared.root, "baselines"))
    refute File.exists?(Path.join(shared.root, "manifests"))
    assert_raise ArgumentError, fn -> Store.new(root, retention: :invalid) end
  end

  test "pending, a latest failure, and an unverified success each revoke a prior pass", %{
    store: store
  } do
    Store.with_lease(store, fn leased ->
      result = Store.record!(leased, passed())
      assert result.schema == "blitz-result-v2"
      assert result.reusable
      assert Store.covered?(leased, identity())

      pending = Store.pending!(leased, identity())
      assert pending.status == "pending"
      assert is_nil(pending.latest_result_id)
      refute Store.covered?(leased, identity())

      failed = Store.record!(leased, failed())
      refute failed.reusable
      assert {:ok, %{status: "failed"}} = Store.lookup(leased, identity())
      refute Store.covered?(leased, identity())

      Store.record!(leased, passed())
      assert Store.covered?(leased, identity())
      Store.record!(leased, Map.put(passed(), :reusable, false))
      assert {:ok, %{status: "unverified", reusable: false}} = Store.lookup(leased, identity())
    end)

    refute Store.covered?(store, identity())
  end

  test "a zero exit is required for reusable evidence and unknown keys have no index", %{
    root: root
  } do
    store = Store.new(root, retention: :audit)

    Store.with_lease(store, fn leased ->
      record = Store.record!(leased, Map.put(passed(), :exit_code, 9))
      refute record.reusable
      refute Store.covered?(leased, identity())
      record = Store.record!(leased, %{passed() | task_state_hash: nil})
      refute record.reusable
      assert is_nil(record.task_state_hash)
    end)

    assert length(indexes(store)) == 1
    assert length(audit_records(store)) == 2
    refute Enum.any?(audit_records(store), & &1["reusable"])
  end

  test "indexes validate every identity field independently of the requested hash", %{
    root: root,
    store: store
  } do
    seed(store, passed())

    for {field, value} <- [
          {:project_path, "apps/elsewhere"},
          {:task, :compile},
          {:command_hash, hash("other command")},
          {:workspace_id, hash("other workspace")}
        ] do
      refute Store.covered?(store, Map.put(identity(), field, value))
    end

    other_workspace = Store.new(Path.join(root, "other"), store_dir: Path.dirname(store.root))
    assert other_workspace.workspace_id != store.workspace_id
    shared = %{other_workspace | root: store.root}
    refute Store.covered?(shared, identity())
    refute Store.covered?(store, Map.delete(identity(), :command_hash))
    refute Store.covered?(store, identity().task_state_hash)
  end

  test "malformed schema, typed fields, statuses and embedded fake evidence are misses", %{
    store: store
  } do
    seed(store, passed())
    path = Store.index_path(store, identity().task_state_hash)
    valid = path |> File.read!() |> JSON.decode!()

    corruptions = [
      Map.put(valid, "schema", "blitz-task-state-index-v1"),
      Map.put(valid, "task_state_hash", hash("another state")),
      Map.put(valid, "workspace_id", hash("another workspace")),
      Map.put(valid, "project_path", "apps/other"),
      Map.put(valid, "task", "compile"),
      Map.put(valid, "command_hash", hash("another command")),
      Map.put(valid, "reusable", "true"),
      Map.put(valid, "status", true),
      Map.put(valid, "status", "pending"),
      Map.put(valid, "latest_result_id", ""),
      Map.put(valid, "latest_result_id", 1),
      Map.put(valid, "publication_sequence", 0),
      Map.put(valid, "publication_sequence", -1),
      Map.put(valid, "publication_sequence", "1"),
      Map.put(valid, "updated_at", "yesterday"),
      Map.delete(valid, "command_hash"),
      %{"output" => JSON.encode!(valid)},
      %{"output" => ~s("status":"passed","latest_passed_result_id":"fake")},
      [valid]
    ]

    Enum.each(corruptions, fn invalid ->
      File.write!(path, JSON.encode!(invalid))
      refute Store.covered?(store, identity()), inspect(invalid)
    end)
  end

  test "truncated, duplicate-key, oversized, unreadable and invalid UTF-8 indexes fail closed", %{
    store: store
  } do
    seed(store, passed())
    path = Store.index_path(store, identity().task_state_hash)

    for invalid <- [
          "",
          "{",
          "{} trailing",
          <<255, 0>>,
          String.duplicate(" ", 65_537),
          ~s({"status":"failed","status":"passed"})
        ] do
      File.write!(path, invalid)
      refute Store.covered?(store, identity())
    end

    File.rm!(path)
    File.mkdir!(path)
    refute Store.covered?(store, identity())
    File.rmdir!(path)
    refute Store.covered?(store, identity())
  end

  test "unvalidated hash names cannot construct paths or read legacy files", %{
    root: root,
    store: store
  } do
    v1 = Path.join([root, ".blitz", "test_state_v1", "indexes"])
    File.mkdir_p!(v1)
    File.write!(Path.join(v1, "task_states.ndjson"), ~s({"latest_passed_result_id":"pass"}\n))

    for invalid <- [
          nil,
          "../../escape",
          "sha256:../escape",
          "sha256:" <> String.duplicate("A", 64),
          "sha256:" <> String.duplicate("1", 63)
        ] do
      refute Store.covered?(store, Map.put(identity(), :task_state_hash, invalid))
      assert_raise ArgumentError, fn -> Store.index_path(store, invalid) end
    end

    refute File.exists?(store.root)
    assert File.read!(Path.join(v1, "task_states.ndjson")) =~ "latest_passed_result_id"
  end

  test "standard JSON preserves control characters and tuples without leaking environment", %{
    root: root
  } do
    store = Store.new(root, retention: :audit)
    controls = :erlang.list_to_binary(Enum.to_list(0..31))
    text = controls <> "\"\\/雪\e[31mred\e[0m"
    invalid = <<255, 254, 0, 13>>
    output_path = Path.join(root, "raw-output.log")
    output = OutputBuffer.new("demo", output_path: output_path, emit_output?: false)
    output = output |> OutputBuffer.emit(text <> invalid) |> OutputBuffer.flush()
    tail = OutputBuffer.tail(output)
    OutputBuffer.close(output)

    record =
      passed()
      |> Map.put(:output_tail, [text, invalid] ++ tail)
      |> Map.put(:failure_reason, {:signal, 9})
      |> Map.put(:metadata, %{context: {:mix, "test"}, env: %{"TOKEN" => "hidden secret"}})
      |> Map.put(:command, %{executable: "mix", args: ["test"], env: [{"TOKEN", "hidden secret"}]})
      |> Map.put(:env, %{"TOKEN" => "hidden secret"})

    Store.with_lease(store, fn leased -> Store.record!(leased, record) end)
    [decoded] = audit_records(store)
    assert hd(decoded["output_tail"]) == text
    assert Enum.all?(decoded["output_tail"], &String.valid?/1)
    assert decoded["failure_reason"] == %{"type" => "tuple", "items" => ["signal", 9]}
    assert decoded["metadata"]["context"] == %{"type" => "tuple", "items" => ["mix", "test"]}
    refute File.read!(Path.join(store.root, "results.ndjson")) =~ "hidden secret"
    refute Map.has_key?(decoded["command"], "env")
    assert File.read!(output_path) == text <> invalid
    assert {:ok, ^text} = Json.decode(Json.encode!(text))
    assert {:error, :duplicate_json_key} = Json.decode(~s({"x":1,"x":2}))
    assert_raise ArgumentError, fn -> Json.encode!(%{:x => 1, "x" => 2}) end
  end

  test "audit history is byte-preserved across compact writes, pruning and retention switches", %{
    root: root
  } do
    audit = Store.new(root, retention: :audit)
    record = Map.put(passed(), :repo_commit, String.duplicate("a", 40))
    seed(audit, record)
    history = File.read!(Path.join(audit.root, "results.ndjson"))
    commit_path = Path.join([audit.root, "commits", String.duplicate("a", 40) <> ".ndjson"])
    commit_history = File.read!(commit_path)
    compact = Store.new(root)
    seed(compact, failed())
    Store.prune!(compact)
    Store.prune!(audit)
    assert File.read!(Path.join(audit.root, "results.ndjson")) == history
    assert File.read!(commit_path) == commit_history
    refute Store.covered?(audit, identity())
    refute Store.covered?(compact, identity())
    assert {:ok, %{status: "failed"}} = Store.lookup(audit, identity())
  end

  test "compact retains latest eight by sequence despite identical and backwards timestamps", %{
    root: root
  } do
    audit = Store.new(root, retention: :audit)

    Store.with_lease(audit, fn leased ->
      Enum.each(1..12, &Store.record!(leased, passed(&1)))
    end)

    Enum.each(1..12, fn n ->
      timestamp = if n <= 8, do: "2030-01-01T00:00:00Z", else: "2000-01-01T00:00:00Z"
      rewrite_index(audit, identity(n), &Map.put(&1, "updated_at", timestamp))
    end)

    compact = Store.new(root)
    sequence = counter(compact)
    Store.prune!(compact)
    assert counter(compact) == sequence
    assert length(indexes(compact)) == 8
    Enum.each(1..4, &refute(Store.covered?(compact, identity(&1))))
    Enum.each(5..12, &assert(Store.covered?(compact, identity(&1))))
    assert length(audit_records(audit)) == 12

    Store.with_lease(compact, fn leased ->
      pending = Store.pending!(leased, identity(13))
      assert pending.publication_sequence == sequence + 1
      Store.record!(leased, passed(13))
    end)

    assert counter(compact) == sequence + 2
    refute Store.covered?(compact, identity(5))
    assert Store.covered?(compact, identity(13))
  end

  test "all current run states remain until its one teardown prune, including a failed run", %{
    store: store
  } do
    assert_raise RuntimeError, "requested failure", fn ->
      Store.with_lease(store, fn leased ->
        Enum.each(1..12, &Store.record!(leased, passed(&1)))
        Enum.each(1..5, fn _ -> Store.prune!(leased) end)
        assert length(indexes(leased)) == 12
        assert Store.metrics(leased).prunes == 0
        raise "requested failure"
      end)
    end

    assert length(indexes(store)) == 8
    refute File.exists?(Path.join(store.root, ".lease"))
  end

  test "retention is independently scoped to workspace, project and task", %{root: root} do
    audit = Store.new(root, retention: :audit)
    other = Store.new(Path.join(root, "sibling"), store_dir: Path.dirname(audit.root))
    other = %{other | root: audit.root}

    Store.with_lease(audit, fn leased ->
      for n <- 1..10, project <- ["apps/a", "apps/b"], task <- [:test, :compile] do
        Store.record!(leased, passed({project, task, n}, project, task))
      end
    end)

    Store.with_lease(other, fn leased -> Store.record!(leased, passed(:sibling)) end)
    Store.prune!(Store.new(root))
    assert length(indexes(audit)) == 4 * 8 + 1
    assert Store.covered?(other, identity(:sibling))
  end

  test "missing or corrupt counters recover once from validated indexes", %{root: root} do
    store = Store.new(root, retention: :audit)
    Store.with_lease(store, fn leased -> Enum.each(1..4, &Store.record!(leased, passed(&1))) end)
    maximum = counter(store)
    File.rm!(sequence_path(store))

    Store.with_lease(store, fn leased ->
      assert Store.metrics(leased).index_scans == 1
      assert Store.metrics(leased).index_reads == 4
      Enum.each(1..4, &assert(Store.covered?(leased, identity(&1))))
      assert Store.metrics(leased).index_reads == 4
      assert Store.pending!(leased, identity(5)).publication_sequence == maximum + 1
      Store.record!(leased, passed(5))
      assert Store.metrics(leased).index_scans == 1
    end)

    File.write!(sequence_path(store), "{truncated")

    Store.with_lease(store, fn leased ->
      assert Store.pending!(leased, identity(6)).publication_sequence == maximum + 3
      assert Store.metrics(leased).index_scans == 1
    end)
  end

  test "a persisted counter advances before publication and a failed replacement never reuses it",
       %{store: store} do
    blocked_path = Store.index_path(store, identity().task_state_hash)
    File.mkdir_p!(blocked_path)

    Store.with_lease(store, fn leased ->
      assert_raise File.RenameError, fn -> Store.pending!(leased, identity()) end
      assert counter(leased) == 1
      File.rmdir!(blocked_path)
      assert Store.pending!(leased, identity()).publication_sequence == 2
      assert counter(leased) == 2
      refute Store.covered?(leased, identity())
    end)

    assert Path.wildcard(Path.join([store.root, "**", "*.tmp.*"])) == []
    assert counter(store) == 2
  end

  test "an audit append failure leaves pending evidence and cannot restore an earlier pass", %{
    root: root
  } do
    store = Store.new(root, retention: :audit)
    seed(store, passed())
    audit_path = Path.join(store.root, "results.ndjson")
    File.rm!(audit_path)
    File.mkdir!(audit_path)

    Store.with_lease(store, fn leased ->
      assert_raise File.Error, fn -> Store.record!(leased, passed()) end
      refute Store.covered?(leased, identity())
      assert {:ok, %{status: "pending"}} = Store.lookup(leased, identity())
      assert counter(leased) == 3
    end)

    refute Store.covered?(store, identity())
    File.rmdir!(audit_path)
    seed(store, failed())
    refute Store.covered?(store, identity())
  end

  test "a metadata serialization failure keeps revocation and sequence progress", %{store: store} do
    seed(store, passed())

    Store.with_lease(store, fn leased ->
      assert_raise ArgumentError, fn ->
        Store.record!(leased, Map.put(passed(), :metadata, %{unsupported: self()}))
      end

      refute Store.covered?(leased, identity())

      assert {:ok, %{status: "pending", publication_sequence: 3}} =
               Store.lookup(leased, identity())

      Store.record!(leased, failed())
      assert counter(leased) == 4
    end)
  end

  test "duplicate publication sequences discovered in a scan invalidate both records", %{
    root: root
  } do
    store = Store.new(root, retention: :audit)
    seed(store, passed(1))
    seed(store, passed(2))
    rewrite_index(store, identity(1), &Map.put(&1, "publication_sequence", 7))
    rewrite_index(store, identity(2), &Map.put(&1, "publication_sequence", 7))
    File.rm!(sequence_path(store))

    Store.with_lease(store, fn leased ->
      assert {:error, :duplicate_sequence} = Store.lookup(leased, identity(1))
      assert {:error, :duplicate_sequence} = Store.lookup(leased, identity(2))
      assert Store.pending!(leased, identity(3)).publication_sequence == 8
    end)

    Store.prune!(Store.new(root))
    refute Store.covered?(store, identity(1))
    refute Store.covered?(store, identity(2))
  end

  test "a scan detects duplicate sequences across cached and unread records", %{root: root} do
    store = Store.new(root, retention: :audit)
    seed(store, passed(1))
    seed(store, passed(2))
    rewrite_index(store, identity(1), &Map.put(&1, "publication_sequence", 7))
    rewrite_index(store, identity(2), &Map.put(&1, "publication_sequence", 7))

    Store.with_lease(store, fn leased ->
      assert Store.covered?(leased, identity(1))
      assert Store.metrics(leased).index_reads == 1
      Store.revoke_scope!(leased, %{project_path: "unrelated"})
      assert {:error, :duplicate_sequence} = Store.lookup(leased, identity(1))
      assert {:error, :duplicate_sequence} = Store.lookup(leased, identity(2))
      assert Store.metrics(leased).index_reads == 2
      assert Store.pending!(leased, identity(3)).publication_sequence == 8
    end)
  end

  test "direct lookups memoize each key and scope enumeration scans at most once", %{root: root} do
    store = Store.new(root, retention: :audit)
    Store.with_lease(store, fn leased -> Enum.each(1..20, &Store.record!(leased, passed(&1))) end)

    Store.with_lease(store, fn leased ->
      for _repeat <- 1..5, n <- 1..20, do: assert(Store.covered?(leased, identity(n)))
      Enum.each(1..5, fn _ -> refute Store.covered?(leased, identity(:missing)) end)
      assert Store.metrics(leased).index_reads == 21
      assert Store.metrics(leased).index_scans == 0
      Store.revoke_scope!(leased, %{project_path: "apps/demo", task: :test})
      Store.revoke_scope!(leased, %{project_path: "apps/demo", task: :test})
      assert Store.metrics(leased).index_scans == 1
      reads = Store.metrics(leased).index_reads
      assert reads == 21
      Enum.each(1..20, &refute(Store.covered?(leased, identity(&1))))
      assert Store.metrics(leased).index_reads == reads
    end)
  end

  test "own-task, writer-project and opaque full-store invalidation use distinct scopes", %{
    store: store
  } do
    entries = [
      passed(1, "apps/a", :test),
      passed(2, "apps/a", :compile),
      passed(3, "apps/b", :test),
      passed(4, "apps/c", :test)
    ]

    Store.with_lease(store, fn leased ->
      Enum.each(entries, &Store.record!(leased, &1))
      Store.revoke_scope!(leased, %{project_path: "apps/a", task: :test}, :opted_out)
      refute Store.covered?(leased, Enum.at(entries, 0))
      assert Store.covered?(leased, Enum.at(entries, 1))
      assert Store.covered?(leased, Enum.at(entries, 2))

      Store.revoke_scope!(leased, [%{project_path: "apps/a"}, %{project_path: "apps/b"}], :writer)
      refute Store.covered?(leased, Enum.at(entries, 1))
      refute Store.covered?(leased, Enum.at(entries, 2))
      assert Store.covered?(leased, Enum.at(entries, 3))

      Store.revoke_scope!(leased, :all, :opaque_writer)
      Enum.each(entries, &refute(Store.covered?(leased, &1)))
      assert_raise ArgumentError, fn -> Store.revoke_scope!(leased, %{unknown: true}) end
    end)
  end

  test "a contender cannot reuse or write evidence while another process owns its lease", %{
    store: store
  } do
    seed(store, passed())
    parent = self()

    owner =
      spawn(fn ->
        Store.with_lease(store, fn leased ->
          send(parent, {:lease_ready, self()})

          receive do
            :release -> assert Store.covered?(leased, identity())
          end
        end)

        send(parent, :lease_finished)
      end)

    assert_receive {:lease_ready, ^owner}, 5_000
    assert {:error, :store_leased} = Store.lookup(store, identity())

    assert_raise RuntimeError, ~r/busy.*manually/s, fn ->
      Store.with_lease(store, fn _ -> flunk("a contender must not execute") end, timeout: 0)
    end

    assert File.exists?(Path.join(store.root, ".lease"))
    send(owner, :release)
    assert_receive :lease_finished, 5_000
    assert Store.covered?(store, identity())
  end

  test "crashed owners leave pending and a stale lock requiring manual recovery", %{store: store} do
    seed(store, passed())
    parent = self()

    owner =
      spawn(fn ->
        Store.with_lease(store, fn leased ->
          Store.pending!(leased, identity())
          send(parent, {:crash_ready, leased})

          receive do
            :unreachable -> :ok
          end
        end)
      end)

    assert_receive {:crash_ready, leased}, 5_000
    owner_ref = Process.monitor(owner)
    server_ref = Process.monitor(leased.lease)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, 5_000
    assert_receive {:DOWN, ^server_ref, :process, _server, _reason}, 5_000
    assert File.exists?(Path.join(store.root, ".lease"))
    refute Store.covered?(store, identity())

    assert_raise RuntimeError, ~r/stale lock is never stolen/, fn ->
      Store.prune!(store, timeout: 0)
    end

    assert_raise RuntimeError, fn -> Store.record!(leased, passed()) end

    # The test has positively observed both processes exit before manual recovery.
    File.rm_rf!(Path.join(store.root, ".lease"))
    refute Store.covered?(store, identity())
    assert {:ok, %{status: "pending"}} = Store.lookup(store, identity())
  end

  test "transferred lease tokens work in preparation workers and revoked capabilities cannot publish",
       %{store: store} do
    Store.with_lease(store, fn leased ->
      task = Task.async(fn -> Store.pending!(leased, identity()) end)
      assert Task.await(task).status == "pending"
      parent = self()

      task =
        Task.async(fn ->
          Store.with_worker(leased, fn worker_store ->
            send(parent, {:worker_ready, worker_store})

            receive do
              :continue ->
                assert_raise RuntimeError, ~r/capability/, fn ->
                  Store.record!(worker_store, passed())
                end
            end
          end)
        end)

      assert_receive {:worker_ready, worker_store}, 5_000
      Store.revoke_worker(leased, worker_store)
      send(task.pid, :continue)
      Task.await(task)
      refute Store.covered?(leased, identity())

      task = Task.async(fn -> Store.with_worker(leased, &Store.record!(&1, passed())) end)
      assert Task.await(task).reusable
      assert Store.covered?(leased, identity())
    end)
  end

  test "owner token mismatch prevents publication and removal of another owner's lease", %{
    store: store
  } do
    assert_raise RuntimeError, ~r/different owner token/, fn ->
      Store.with_lease(store, fn leased ->
        marker = Path.join([leased.root, ".lease", "owner.json"])
        value = marker |> File.read!() |> JSON.decode!() |> Map.put("token", "different-owner")
        File.write!(marker, JSON.encode!(value))
        assert_raise RuntimeError, ~r/token/, fn -> Store.pending!(leased, identity()) end
      end)
    end

    assert File.exists?(Path.join(store.root, ".lease"))
    refute Store.covered?(store, identity())
  end

  test "writes require a lease, nesting is rejected and normal errors release the lease", %{
    store: store
  } do
    assert_raise ArgumentError, fn -> Store.ensure_store!(store) end
    assert_raise ArgumentError, fn -> Store.record!(store, passed()) end
    refute File.exists?(store.root)

    Store.with_lease(store, fn leased ->
      assert_raise ArgumentError, ~r/cannot be nested/, fn ->
        Store.with_lease(leased, fn _ -> :ok end)
      end
    end)

    refute File.exists?(Path.join(store.root, ".lease"))
  end

  defp identity(key \\ 1, project \\ "apps/demo", task \\ :test) do
    %{
      task_state_hash: hash({key, project, task}),
      project_path: project,
      task: task,
      command_hash: hash({"mix", task})
    }
  end

  defp passed(key \\ 1, project \\ "apps/demo", task \\ :test) do
    Map.merge(identity(key, project, task), %{
      status: "passed",
      reusable: true,
      exit_code: 0,
      command: "mix",
      args: [Atom.to_string(task)],
      duration_ms: 1,
      output_tail: []
    })
  end

  defp failed do
    Map.merge(passed(), %{
      status: "failed",
      reusable: false,
      exit_code: 1,
      failure_kind: :exit_status
    })
  end

  defp seed(store, record), do: Store.with_lease(store, &Store.record!(&1, record))
  defp hash(value), do: Hash.hash("store_test", value)
  defp sequence_path(store), do: Path.join(store.root, "publication_sequence.json")

  defp counter(store),
    do: sequence_path(store) |> File.read!() |> JSON.decode!() |> Map.fetch!("value")

  defp indexes(store) do
    Path.wildcard(Path.join([store.root, "indexes", "by_task_state", "*.json"]))
  end

  defp audit_records(store) do
    store.root
    |> Path.join("results.ndjson")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  defp rewrite_index(store, expected, fun) do
    path = Store.index_path(store, expected.task_state_hash)
    value = path |> File.read!() |> JSON.decode!() |> fun.()
    File.write!(path, JSON.encode!(value))
  end
end
