defmodule Blitz.StoreTest do
  use ExUnit.Case, async: true

  alias Blitz.TestState.{Hash, Store}
  alias Blitz.TestSupport.Fixture

  setup do
    %{root: Fixture.temporary!("current-store")}
  end

  defp identity(input, variant \\ "variant", project \\ ".") do
    %{
      project_path: project,
      task: "test",
      command_hash: Hash.hash("variant", variant),
      task_state_hash: Hash.hash("input", input)
    }
  end

  defp pass(store, expected) do
    Store.record!(store, Map.merge(expected, %{status: "passed", reusable: true, exit_code: 0}))
  end

  test "one current record replaces older inputs but distinct variants coexist", %{root: root} do
    store = Store.new(root)
    old = identity("old")
    current = identity("new")
    other = identity("old", "other")
    assert store.root == Path.join([root, ".blitz", "test_state_v3"])
    refute Store.covered?(store, old)
    refute File.exists?(store.root)

    Store.with_owner(store, fn owned ->
      pass(owned, old)
      pass(owned, other)
      assert Store.covered?(owned, old)
      Store.pending!(owned, current)
      refute Store.covered?(owned, old)
      refute Store.covered?(owned, current)
      pass(owned, current)
      assert Store.covered?(owned, current)
    end)

    assert Store.record_path(store, old) == Store.record_path(store, current)
    refute Store.covered?(store, old)
    assert Store.covered?(store, current)
    assert Store.covered?(store, other)
    assert length(Path.wildcard(Path.join(store.root, "workspaces/**/records/**/*.json"))) == 2
  end

  test "failed, unverified and malformed records never authorize reuse", %{root: root} do
    store = Store.new(root)
    expected = identity("input")

    Store.with_owner(store, fn owned ->
      pass(owned, expected)
      Store.pending!(owned, expected)

      Store.record!(
        owned,
        Map.merge(expected, %{status: "failed", reusable: false, exit_code: 1})
      )

      refute Store.covered?(owned, expected)

      Store.record!(
        owned,
        Map.merge(expected, %{status: "passed", reusable: false, exit_code: 0})
      )

      refute Store.covered?(owned, expected)
      pass(owned, expected)
    end)

    path = Store.record_path(store, expected)
    File.write!(path, ~s({"status":"passed","status":"failed"}))
    refute Store.covered?(store, expected)
    File.write!(path, String.duplicate("x", 65_537))
    refute Store.covered?(store, expected)
  end

  test "explicit roots isolate workspaces and leave older schemas untouched", %{root: root} do
    directory = Path.join(root, "shared")

    for version <- ["v1", "v2"] do
      File.mkdir_p!(Path.join(directory, version))
      File.write!(Path.join([directory, version, "keep"]), version)
    end

    sibling = Path.join(root, "sibling")
    File.mkdir!(sibling)
    store = Store.new(root, store_dir: directory)
    other = Store.new(sibling, store_dir: directory)
    assert store.root == Path.join(directory, "v3")
    a = identity("same", "variant", ".")
    b = identity("same", "variant", "child")

    Store.with_owner(store, fn owned ->
      pass(owned, a)
      pass(owned, b)
    end)

    Store.with_owner(other, &pass(&1, a))
    Store.with_owner(store, &Store.revoke_scope!(&1, %{project_path: "."}))
    refute Store.covered?(store, a)
    assert Store.covered?(store, b)
    assert Store.covered?(other, a)

    for version <- ["v1", "v2"],
        do: assert(File.read!(Path.join([directory, version, "keep"])) == version)
  end

  test "publication is owner-only and contention is conservative", %{root: root} do
    store = Store.new(root)
    expected = identity("input")
    assert_raise ArgumentError, fn -> Store.pending!(store, expected) end

    Store.with_owner(store, fn owned ->
      pass(owned, expected)
      refute Store.covered?(store, expected)

      contender =
        Task.async(fn ->
          assert_raise ArgumentError, fn -> Store.pending!(owned, expected) end

          assert_raise RuntimeError, ~r/store busy/, fn ->
            Store.with_owner(store, fn _ -> :ok end, timeout: 0)
          end
        end)

      Task.await(contender)
      assert Store.covered?(owned, expected)
    end)

    refute File.exists?(Path.join(store.root, ".owner"))
    assert Store.covered?(store, expected)
  end
end
