defmodule Blitz.LocalLockTest do
  use ExUnit.Case, async: true

  alias Blitz.LocalLock
  alias Blitz.MixWorkspace.MixInspector
  alias Blitz.TestState.Observation

  setup do
    %{table: LocalLock.new_table(:local_lock_test)}
  end

  test "same-key callers advance in order while independent keys proceed", %{table: table} do
    {first, first_ref} = worker(table, :shared, :first)
    assert_receive {:entered, :first, ^first}, 5_000
    {second, second_ref} = worker(table, :shared, :second)
    await_queue(table, :shared, 2)
    {third, third_ref} = worker(table, :shared, :third)
    await_queue(table, :shared, 3)

    {other, other_ref} = worker(table, :other, :other)
    assert_receive {:entered, :other, ^other}, 5_000
    refute_received {:entered, :second, _pid}
    refute_received {:entered, :third, _pid}
    release(other, other_ref)
    release(first, first_ref)
    assert_receive {:entered, :second, ^second}, 5_000
    refute_received {:entered, :third, _pid}
    release(second, second_ref)
    assert_receive {:entered, :third, ^third}, 5_000
    release(third, third_ref)
    assert :sys.get_state(server(table)).queues == %{}
    assert :sys.get_state(server(table)).tickets == %{}
  end

  test "dead holders and canceled waiters cannot strand a key", %{table: table} do
    {holder, holder_ref} = worker(table, :shared, :holder)
    assert_receive {:entered, :holder, ^holder}, 5_000
    {canceled, canceled_ref} = worker(table, :shared, :canceled)
    await_queue(table, :shared, 2)
    {next, next_ref} = worker(table, :shared, :next)
    await_queue(table, :shared, 3)

    Process.exit(canceled, :kill)
    assert_receive {:DOWN, ^canceled_ref, :process, ^canceled, :killed}, 5_000
    await_queue(table, :shared, 2)
    Process.exit(holder, :kill)
    assert_receive {:DOWN, ^holder_ref, :process, ^holder, :killed}, 5_000
    assert_receive {:entered, :next, ^next}, 5_000
    refute_received {:entered, :canceled, _pid}
    release(next, next_ref)
    assert LocalLock.with_lock(table, :shared, fn -> :reused end) == :reused
    assert :sys.get_state(server(table)).tickets == %{}
  end

  test "exceptions release tickets and recursive acquisition fails without waiting", %{
    table: table
  } do
    assert_raise RuntimeError, "failed read", fn ->
      LocalLock.with_lock(table, :shared, fn -> raise "failed read" end)
    end

    assert_raise ArgumentError, "recursive invocation-local lock", fn ->
      LocalLock.with_lock(table, :shared, fn ->
        LocalLock.with_lock(table, :shared, fn -> :unexpected end)
      end)
    end

    assert LocalLock.with_lock(table, :shared, fn -> :reused end) == :reused
    assert :sys.get_state(server(table)).tickets == %{}
  end

  test "explicit teardown and owner death stop the service" do
    table = LocalLock.new_table(:explicit_close)
    lock = server(table)
    ref = Process.monitor(lock)
    LocalLock.delete_table(table)
    assert_receive {:DOWN, ^ref, :process, ^lock, :normal}, 5_000
    assert :ets.info(table) == :undefined

    parent = self()

    {owner, owner_ref} =
      spawn_monitor(fn ->
        table = LocalLock.new_table(:owner_death)
        send(parent, {:owned, table, server(table)})

        receive do
          :stop -> :ok
        after
          5_000 -> exit(:owner_gate_timeout)
        end
      end)

    assert_receive {:owned, owned, service}, 5_000
    service_ref = Process.monitor(service)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, 5_000
    assert_receive {:DOWN, ^service_ref, :process, ^service, :normal}, 5_000
    assert :ets.info(owned) == :undefined
  end

  test "a queued terminal read cannot reuse a pre-boundary observation", %{table: table} do
    opts = [observation_cache: table]
    parent = self()

    first =
      Task.async(fn ->
        Observation.read(opts, :fact, fn ->
          send(parent, :old_read_started)

          receive do
            :finish -> :old
          after
            5_000 -> exit(:read_gate_timeout)
          end
        end)
      end)

    assert_receive :old_read_started, 5_000

    second =
      Task.async(fn ->
        Observation.read(Keyword.put(opts, :fresh_observation?, true), :fact, fn -> :new end)
      end)

    await_queue(table, {Observation, {:input_fact, :fact}}, 2)
    send(first.pid, :finish)
    assert Task.await(first, 5_000) == {:old, :read}
    assert Task.await(second, 5_000) == {:new, :read}
    assert Observation.read(opts, :fact, fn -> :unexpected end) == {:new, :cached}
  end

  test "terminal leaf reuse is limited to the current verification and mutation scope", %{
    table: table
  } do
    opts = [observation_cache: table]
    leaf = {:file_content, "/scope/file", :signature}
    tree = {:project, "/scope", []}
    first = Keyword.put(opts, :fresh_observation?, make_ref())
    second = Keyword.put(opts, :fresh_observation?, make_ref())

    assert Observation.read(opts, leaf, fn -> :old end) == {:old, :read}
    assert Observation.read(first, leaf, fn -> :first end) == {:first, :read}

    for value <- [:one, :two] do
      assert Observation.read_composite(first, tree, fn read_opts ->
               assert Observation.read(read_opts, leaf, fn -> flunk("repeated leaf") end) ==
                        {:first, :cached}

               value
             end) == {value, :read}
    end

    assert Observation.read(second, leaf, fn -> :second end) == {:second, :read}
    assert Observation.read(first, leaf, fn -> :refreshed end) == {:refreshed, :read}
    assert :ok = Observation.invalidate(opts, ["/scope"])
    assert Observation.read(first, leaf, fn -> :mutated end) == {:mutated, :read}

    assert Observation.read(first, leaf, fn -> flunk("current leaf lost") end) ==
             {:mutated, :cached}

    assert Observation.read(opts, leaf, fn -> flunk("current publication lost") end) ==
             {:mutated, :cached}
  end

  test "a refresh withdraws the prior publication and a killed refresh cannot restore it", %{
    table: table
  } do
    opts = [observation_cache: table]
    assert Observation.read(opts, :fact, fn -> :old end) == {:old, :read}
    parent = self()

    refresh =
      Task.async(fn ->
        Observation.read(Keyword.put(opts, :fresh_observation?, true), :fact, fn ->
          send(parent, :refresh_started)

          receive do
            :finish -> :unexpected
          after
            5_000 -> exit(:refresh_gate_timeout)
          end
        end)
      end)

    assert_receive :refresh_started, 5_000
    reader = Task.async(fn -> Observation.read(opts, :fact, fn -> :new end) end)
    await_queue(table, {Observation, {:input_fact, :fact}}, 2)
    assert Task.shutdown(refresh, :brutal_kill) == nil
    assert Task.await(reader, 5_000) == {:new, :read}
    assert Observation.read(opts, :fact, fn -> :unexpected end) == {:new, :cached}
  end

  test "a read overtaken by a mutation cannot repopulate the current generation", %{table: table} do
    opts = [observation_cache: table]
    parent = self()

    first =
      Task.async(fn ->
        Observation.read(opts, :fact, fn ->
          send(parent, :old_generation_started)

          receive do
            :finish -> :old
          after
            5_000 -> exit(:read_gate_timeout)
          end
        end)
      end)

    assert_receive :old_generation_started, 5_000
    assert :ok = Observation.invalidate(opts)
    send(first.pid, :finish)
    assert Task.await(first, 5_000) == {:old, :read}
    assert :ets.lookup(table, {:input_fact, :fact}) == []
    assert Observation.read(opts, :fact, fn -> :new end) == {:new, :read}
    assert Observation.read(opts, :fact, fn -> :unexpected end) == {:new, :cached}
  end

  test "fresh inspection invalidates resolved and declared inputs, not unrelated roots", %{
    table: table
  } do
    opts = [observation_cache: table, extra_config_inputs: %{"/scope/dep" => ["/shared/config"]}]
    paths = ["/scope/consumer/file", "/scope/dep/file", "/shared/config", "/unrelated/file"]
    facts = Enum.map(paths, &{:file_content, &1, :signature})

    for fact <- facts do
      assert Observation.read(opts, fact, fn -> :old end) == {:old, :read}
    end

    observation = %{
      "materialization" => %{"status" => "ok", "required" => [%{"path" => "/scope/dep"}]}
    }

    assert :ok =
             MixInspector.invalidate_observed_inputs(
               opts,
               "/scope/consumer",
               {:ok, observation}
             )

    for fact <- Enum.take(facts, 3) do
      assert Observation.read(opts, fact, fn -> :new end) == {:new, :read}
    end

    unrelated = List.last(facts)

    assert Observation.read(opts, unrelated, fn -> flunk("unrelated observation lost") end) ==
             {:old, :cached}

    assert :ok =
             MixInspector.invalidate_observed_inputs(
               opts,
               "/scope/consumer",
               {:unknown, :failure}
             )

    assert Observation.read(opts, unrelated, fn -> :new end) == {:new, :read}
  end

  test "scoped invalidation leaves unrelated input facts reusable", %{table: table} do
    opts = [observation_cache: table]
    a = {:file_content, "/scope/a/file", :signature}
    b = {:file_content, "/scope/b/file", :signature}
    assert Observation.read(opts, a, fn -> :a end) == {:a, :read}
    assert Observation.read(opts, b, fn -> :b end) == {:b, :read}
    assert :ok = Observation.invalidate(opts, ["/scope/a"])
    assert Observation.read(opts, a, fn -> :new end) == {:new, :read}
    assert Observation.read(opts, b, fn -> :unexpected end) == {:b, :cached}
  end

  test "scoped mutations cover ancestors, descendants and explicit input sets", %{table: table} do
    opts = [observation_cache: table]
    tree = {:project, "/scope/a", []}
    leaf = {:file_content, "/scope/a/child", :signature}
    sibling = {:file_content, "/scope/a2/child", :signature}
    inputs = {:explicit_inputs, "/project", ["/scope/a", "/external/config"], []}
    outside = {:file_content, "/outside/file", :signature}

    for fact <- [tree, leaf, sibling, inputs, outside] do
      assert Observation.read(opts, fact, fn -> :old end) == {:old, :read}
    end

    assert :ok = Observation.invalidate(opts, ["/scope/a/child", "/external/config"])

    for fact <- [tree, leaf, inputs] do
      assert Observation.read(opts, fact, fn -> :new end) == {:new, :read}
    end

    for fact <- [sibling, outside] do
      assert Observation.read(opts, fact, fn -> flunk("unrelated mutation") end) ==
               {:old, :cached}
    end

    assert :ok = Observation.invalidate(opts, ["/scope"])
    assert Observation.read(opts, leaf, fn -> :latest end) == {:latest, :read}
    assert Observation.read(opts, sibling, fn -> :latest end) == {:latest, :read}
    assert Observation.read(opts, outside, fn -> :unexpected end) == {:old, :cached}

    assert :ok = Observation.invalidate(opts, ["/"])
    assert Observation.read(opts, outside, fn -> :latest end) == {:latest, :read}
  end

  test "concurrent scoped mutations cannot restore an overlapping in-flight fact", %{table: table} do
    opts = [observation_cache: table]
    parent = self()
    fact = {:explicit_inputs, "/scope", ["/scope/a", "/elsewhere/b"], []}
    unrelated = {:file_content, "/other/file", :signature}
    assert Observation.read(opts, unrelated, fn -> :old end) == {:old, :read}

    reader =
      Task.async(fn ->
        Observation.read(opts, fact, fn ->
          send(parent, :read_started)

          receive do
            :finish -> :old
          after
            5_000 -> exit(:read_gate_timeout)
          end
        end)
      end)

    assert_receive :read_started, 5_000

    mutations =
      for paths <- [["/scope/a/child", "/scope/c"], ["/elsewhere", "/scope/a"]] do
        Task.async(fn -> Observation.invalidate(opts, paths) end)
      end

    assert Task.await_many(mutations, 5_000) == [:ok, :ok]
    send(reader.pid, :finish)
    assert Task.await(reader, 5_000) == {:old, :read}
    assert Observation.read(opts, fact, fn -> :new end) == {:new, :read}
    assert Observation.read(opts, unrelated, fn -> :unexpected end) == {:old, :cached}
  end

  test "a killed observation worker cannot publish or strand the next reader", %{table: table} do
    opts = [observation_cache: table]
    parent = self()

    task =
      Task.async(fn ->
        Observation.read(opts, :fact, fn ->
          send(parent, :canceled_read_started)

          receive do
            :finish -> :unexpected
          after
            5_000 -> exit(:read_gate_timeout)
          end
        end)
      end)

    assert_receive :canceled_read_started, 5_000
    assert Task.shutdown(task, :brutal_kill) == nil
    assert :ets.lookup(table, {:input_fact, :fact}) == []
    assert Observation.read(opts, :fact, fn -> :new end) == {:new, :read}
    assert Observation.read(opts, :fact, fn -> :unexpected end) == {:new, :cached}
  end

  defp worker(table, key, label) do
    parent = self()

    spawn_monitor(fn ->
      LocalLock.with_lock(table, key, fn ->
        send(parent, {:entered, label, self()})

        receive do
          :release -> :ok
        after
          5_000 -> exit(:worker_gate_timeout)
        end
      end)
    end)
  end

  defp release(pid, ref) do
    send(pid, :release)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 5_000
  end

  defp server(table), do: :ets.lookup_element(table, LocalLock, 2)

  # Wait for the actual server queue, not a guessed contention interval.
  defp await_queue(table, key, size) do
    await_queue(server(table), key, size, System.monotonic_time(:millisecond) + 5_000)
  end

  defp await_queue(lock, key, size, deadline) do
    entries = Map.get(:sys.get_state(lock).queues, key, [])

    if length(entries) != size do
      assert System.monotonic_time(:millisecond) < deadline, "lock queue did not reach #{size}"
      Process.sleep(1)
      await_queue(lock, key, size, deadline)
    end
  end
end
