defmodule Blitz.IdentityTest do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.Fixture, only: [git!: 2]

  alias Blitz.LocalLock
  alias Blitz.TestState.{FileFingerprint, Git, Hash, Observation, Probe}
  alias Blitz.TestSupport.Fixture

  setup do
    root = Fixture.temporary!("identity")
    File.write!(Path.join(root, "mix.exs"), "# owned project\n")
    %{root: root}
  end

  test "typed v3 hashes preserve keys, tuple and list types and keyword order" do
    refute Hash.hash("x", %{nil => 1}) == Hash.hash("x", %{false => 1})
    refute Hash.hash("x", %{:a => 1}) == Hash.hash("x", %{"a" => 1})
    refute Hash.hash("x", {1, 2}) == Hash.hash("x", [1, 2])
    refute Hash.hash("x", a: 1, a: 2) == Hash.hash("x", a: 2, a: 1)
    assert Hash.hash("x", %{a: 1, b: 2}) == Hash.hash("x", %{b: 2, a: 1})
    assert {:unknown, _} = Hash.safe_hash("x", fn -> :ok end)
    assert {:unknown, _} = Hash.safe_hash("x", self())
    assert is_nil(Hash.hash("x", make_ref()))
    assert Hash.short(nil) == "unknown"
  end

  test "preencoded category lists retain the exact typed v3 hash" do
    entries = [
      {"a.ex", %{status: :present, content_digest: Hash.bytes("a")}},
      {"b.ex", %{status: :missing, kind: :file}}
    ]

    assert Hash.hash_encoded_list("files:source", Enum.map(entries, &Hash.canonical/1)) ==
             Hash.hash("files:source", entries)

    assert Hash.hash_encoded_list("files:extra", []) == Hash.hash("files:extra", [])
    assert is_nil(Hash.hash_encoded_list("files:source", [{:unknown, :unknown_file}]))
  end

  test "typed map encoding preserves struct identity without Enumerable coercion" do
    uri = %URI{scheme: "https", host: "example.invalid"}
    assert {:ok, digest} = Hash.safe_hash("struct", uri)
    refute digest == Hash.hash("struct", Map.from_struct(uri))

    assert {:unknown, :unsupported_semantic_term} =
             Hash.safe_hash("struct", %{__struct__: URI, unsupported: self()})
  end

  test "streamed snapshot shares reads across categories and keeps raw bytes", %{root: root} do
    File.mkdir_p!(Path.join(root, "lib"))
    bytes = :binary.copy(<<0, 255, 42, 13, 10>>, 2_200_000)
    File.write!(Path.join(root, "lib/large.ex"), bytes)
    snapshot = FileFingerprint.project(root, ".")
    assert snapshot.status == :ok
    assert snapshot.counters.file_opens == 2
    assert snapshot.counters.file_bytes == byte_size(bytes) + byte_size("# owned project\n")
    assert snapshot.entries["lib/large.ex"].content_digest == Hash.bytes(bytes)

    semantic =
      snapshot.entries
      |> Enum.map(fn {path, entry} -> {path, Map.drop(entry, [:identity, :target_identity])} end)
      |> Enum.sort_by(&elem(&1, 0))

    assert snapshot.files_hash == Hash.hash("files:files", semantic)

    source = Enum.reject(semantic, fn {path, _entry} -> path == "mix.lock" end)
    assert snapshot.source_hash == Hash.hash("files:source", source)
    assert snapshot.format_hash == Hash.hash("files:format", source)
    assert snapshot.credo_hash == Hash.hash("files:credo", source)
  end

  test "a guard shares regular file reads only within the current observation", %{root: root} do
    File.mkdir_p!(Path.join(root, "lib"))
    source = Path.join(root, "lib/value.ex")
    File.write!(source, "one")
    cache = LocalLock.new_table(:observation)
    counters = :ets.new(:counts, [:set, :public])
    opts = [observation_cache: cache, counters: counters]

    guard = FileFingerprint.path_tree(root, opts)
    assert is_binary(guard)
    assert :ets.lookup_element(counters, :file_opens, 2) == 2
    snapshot = FileFingerprint.project(root, ".", Keyword.put(opts, :source_paths, ["src"]))
    assert snapshot.files_hash == guard
    assert snapshot.source_hash != FileFingerprint.project(root, ".").source_hash
    assert :ets.lookup_element(counters, :file_opens, 2) == 2

    File.write!(source, "a different size")
    changed = FileFingerprint.project(root, ".", opts)
    refute changed.files_hash == guard
    assert :ets.lookup_element(counters, :file_opens, 2) == 3

    FileFingerprint.reset_observation(opts)
    File.write!(source, "b different size")
    refute FileFingerprint.path_tree(root, opts) == changed.files_hash
    assert :ets.lookup_element(counters, :file_opens, 2) == 5

    File.rm!(Path.join(root, "mix.exs"))
    FileFingerprint.reset_observation(opts)
    assert is_nil(FileFingerprint.path_tree(root, opts))
  end

  test "shared observations respect the terminal read boundary", %{root: root} do
    File.mkdir_p!(Path.join(root, "lib"))
    source = Path.join(root, "lib/value.ex")
    File.write!(source, "one")
    cache = LocalLock.new_table(:shared_observation)
    counters = :ets.new(:counts, [:set, :public])
    opts = [observation_cache: cache, counters: counters]
    initial = FileFingerprint.project(root, ".", opts)
    count = :ets.lookup_element(counters, :file_opens, 2)
    assert FileFingerprint.project(root, ".", opts) == initial
    assert :ets.lookup_element(counters, :file_opens, 2) == count

    File.write!(source, "two")

    terminal = Keyword.put(opts, :observation_after, Observation.boundary())
    current = FileFingerprint.project(root, ".", terminal)

    refute current.source_hash == initial.source_hash
    assert :ets.lookup_element(counters, :file_opens, 2) > count

    # A differently selected composite cannot use an old pre-command leaf.
    # The already current bytes can, however, supply both post-command views.
    count = :ets.lookup_element(counters, :file_opens, 2)
    other = FileFingerprint.project(root, ".", Keyword.put(terminal, :source_paths, ["src"]))
    assert other.files_hash == current.files_hash
    assert :ets.lookup_element(counters, :file_opens, 2) == count

    # Keep length and mtime unchanged, and require bytes after the next fence.
    modified = File.stat!(source).mtime
    File.write!(source, "six")
    File.touch!(source, modified)
    next = Keyword.put(opts, :observation_after, Observation.boundary())
    refute FileFingerprint.project(root, ".", next).source_hash == current.source_hash
    assert :ok = Observation.invalidate(opts, [root])
  end

  @tag skip:
         if(Blitz.ProcessExecution.supported?(),
           do: false,
           else: "bounded Git cleanup is unavailable"
         )
  test "declared configuration reads resolved and explicit inputs without a Git inventory", %{
    root: root
  } do
    File.mkdir_p!(Path.join(root, "lib/nested"))
    File.mkdir_p!(Path.join(root, "settings"))
    File.write!(Path.join(root, "lib/value.ex"), "ordinary source")
    File.write!(Path.join(root, "lib/nested/.formatter.exs"), "[]")
    File.write!(Path.join(root, "settings/config.exs"), "ignored configuration")
    File.write!(Path.join(root, "custom.lock"), "%{}")
    File.write!(Path.join(root, ".gitignore"), "settings/\ncustom.lock\nlib/ignored/\n")
    Fixture.init_git!(root)

    counters = :ets.new(:configuration_counts, [:set, :public])

    opts = [
      lockfile: "custom.lock",
      config_paths: ["settings", ".formatter.exs", ".credo.exs"],
      format_patterns: ["lib/*/.formatter.exs"],
      counters: counters
    ]

    full = FileFingerprint.project(root, ".", opts)
    assert full.status == :ok

    :ets.insert(counters, {:git_subprocesses, 0})
    config = FileFingerprint.configuration_inputs(root, [], opts)
    assert config.reasons == []
    assert :ets.lookup_element(counters, :git_subprocesses, 2) == 0
    assert config.counters.file_opens < full.counters.file_opens
    assert Map.has_key?(config.entries, "settings/config.exs")
    assert Map.has_key?(config.entries, "custom.lock")
    assert Map.has_key?(config.entries, "lib/nested/.formatter.exs")
    refute Map.has_key?(config.entries, "lib/value.ex")

    File.write!(Path.join(root, "lib/value.ex"), "changed source")
    assert FileFingerprint.configuration_inputs(root, [], opts).hash == config.hash
    refute FileFingerprint.project(root, ".", opts).source_hash == full.source_hash

    File.mkdir_p!(Path.join(root, "lib/ignored"))
    File.write!(Path.join(root, "lib/ignored/.formatter.exs"), "[inputs: []]")
    changed = FileFingerprint.configuration_inputs(root, [], opts)
    assert changed.reasons == []
    assert Map.has_key?(changed.entries, "lib/ignored/.formatter.exs")
    refute changed.hash == config.hash
  end

  test "incidental nested configuration remains a validation input", %{root: root} do
    File.mkdir_p!(Path.join(root, "lib/nested"))
    path = "lib/nested/.credo.exs"
    File.write!(Path.join(root, path), "original")

    guard = FileFingerprint.configuration_inputs(root, [], [])
    explicit = FileFingerprint.configuration_inputs(root, [path], [])
    validation = FileFingerprint.project(root, ".")

    File.write!(Path.join(root, path), "changed")
    assert FileFingerprint.configuration_inputs(root, [], []).hash == guard.hash
    refute FileFingerprint.configuration_inputs(root, [path], []).hash == explicit.hash
    refute FileFingerprint.project(root, ".").config_hash == validation.config_hash
  end

  test "nonrepo traversal prunes artifacts and nested ownership before reading", %{root: root} do
    for path <- ["_build/a", "deps/a", "doc/a", "apps/nested", "docs", "test", "fixtures"] do
      File.mkdir_p!(Path.join(root, path))
      File.write!(Path.join([root, path, "input.ex"]), "content")
    end

    File.write!(Path.join(root, "apps/nested/mix.exs"), "# child")
    snapshot = FileFingerprint.project(root, ".")
    assert snapshot.status == :ok
    assert Map.has_key?(snapshot.entries, "docs/input.ex")
    assert Map.has_key?(snapshot.entries, "test/input.ex")
    assert Map.has_key?(snapshot.entries, "fixtures/input.ex")
    refute Enum.any?(Map.keys(snapshot.entries), &String.starts_with?(&1, "apps/nested/"))
    refute Enum.any?(Map.keys(snapshot.entries), &String.starts_with?(&1, "_build/"))
    assert snapshot.counters.file_opens == 4
  end

  test "missing root is unknown while optional absent lock is a known marker", %{root: root} do
    assert FileFingerprint.project(root, ".").entries["mix.lock"].status == :missing
    assert FileFingerprint.project(Path.join(root, "absent"), ".").status == :unknown
  end

  test "configured store is excluded exactly and ignored invalidators remain inputs", %{
    root: root
  } do
    File.mkdir_p!(Path.join(root, "state/v2"))
    File.write!(Path.join(root, "state/v2/index.json"), "ignored")
    File.write!(Path.join(root, "state_source.ex"), "kept")
    File.write!(Path.join(root, "private.settings"), "one")
    opts = [store_dir: Path.join(root, "state/v2"), invalidators: ["private.settings"]]
    before = FileFingerprint.project(root, ".", opts)
    File.write!(Path.join(root, "private.settings"), "two")
    later = FileFingerprint.project(root, ".", opts)
    refute before.extra_hash == later.extra_hash
    assert Map.has_key?(later.entries, "state_source.ex")
    refute Map.has_key?(later.entries, "state/v2/index.json")
  end

  test "regular symlink identity and content are inputs and undeclared escapes are unknown", %{
    root: root
  } do
    File.write!(Path.join(root, "target"), "target")

    if File.ln_s("target", Path.join(root, "alias")) == :ok do
      original = FileFingerprint.project(root, ".")
      assert original.entries["alias"].kind == :symlink
      File.mkdir_p!(Path.join(root, ".blitz"))
      File.rename!(Path.join(root, "target"), Path.join(root, ".blitz/target"))
      File.ln_s!(".blitz/target", Path.join(root, "target"))
      refined = FileFingerprint.refine(original, [])
      assert refined.entries["target"].kind == :symlink
      refute refined.files_hash == original.files_hash
      File.rm!(Path.join(root, "alias"))
      File.ln_s!("../outside", Path.join(root, "alias"))
      assert FileFingerprint.project(root, ".").status == :unknown
    end
  end

  test "refinement reads bytes even when a previous stat identity matches", %{root: root} do
    path = Path.join(root, "value.ex")
    File.write!(path, "old")
    previous = FileFingerprint.project(root, ".")
    File.write!(path, "new")
    current = FileFingerprint.project(root, ".")

    # Simulate a same-size, same-timestamp edit without a wall-clock race.
    seed =
      put_in(previous, [:entries, "value.ex", :identity], current.entries["value.ex"].identity)

    refined = FileFingerprint.refine(seed, [])

    assert refined.entries["value.ex"].content_digest == Hash.bytes("new")
    assert refined.files_hash == current.files_hash
    refute refined.files_hash == previous.files_hash
  end

  test "directory aliases resolve to a single canonical node", %{root: root} do
    File.mkdir_p!(Path.join(root, "actual"))

    if File.ln_s("actual", Path.join(root, "alias")) == :ok do
      assert FileFingerprint.canonical_root(Path.join(root, "alias")) ==
               FileFingerprint.canonical_root(Path.join(root, "actual"))
    end
  end

  @tag skip:
         if(Blitz.ProcessExecution.supported?(),
           do: false,
           else: "bounded Git cleanup is unavailable"
         )
  test "Git uses NUL paths for newline names, deletion and invalid references", %{root: root} do
    if System.find_executable("git") do
      git!(root, ["init"])
      git!(root, ["config", "user.email", "identity@example.invalid"])
      git!(root, ["config", "user.name", "Identity Test"])
      name = "with space\tand\nnewline.ex"
      File.write!(Path.join(root, name), "one")
      git!(root, ["add", "--all"])
      git!(root, ["commit", "-m", "fixture"])
      File.rm!(Path.join(root, name))
      assert {:ok, files} = Git.repo_files(root)
      assert name in files
      assert {:ok, changed} = Git.changed_files(root)
      assert name in changed
      assert :unknown = Git.changed_files(root, base: "not-a-reference")
      assert FileFingerprint.project(root, ".").entries[name].status == :missing
    end
  end

  @tag skip:
         if(Blitz.ProcessExecution.supported?(),
           do: false,
           else: "bounded Git cleanup is unavailable"
         )
  test "one tagged inventory preserves index checks and caller-specific scope", %{root: root} do
    Fixture.init_git!(root)
    git!(root, ["update-index", "--skip-worktree", "mix.exs"])
    commit = String.trim(git!(root, ["rev-parse", "HEAD"]))
    git!(root, ["update-index", "--add", "--cacheinfo", "160000,#{commit},vendor"])
    name = "H 100644 #{commit} 0\twith\nnewline.ex"
    File.write!(Path.join(root, name), "untracked")

    cache = LocalLock.new_table(:inventory)
    counters = :ets.new(:counts, [:set, :public])
    opts = [observation_cache: cache, counters: counters]

    assert {:unknown, :undeclared_gitlink} = Git.files(root, opts)
    declared = Keyword.put(opts, :declared_roots, [Path.join(root, "vendor")])
    assert {:ok, files} = Git.files(root, declared)
    assert Enum.sort(files) == Enum.sort(["mix.exs", "vendor", name])
    assert {:unknown, :undeclared_gitlink} = Git.files(root, opts)
    assert :ets.lookup_element(counters, :git_subprocesses, 2) == 1

    File.write!(Path.join(root, "new.ex"), "new inventory entry")
    Git.reset_observation(opts)
    assert {:ok, files} = Git.files(root, declared)
    assert "new.ex" in files
    assert :ets.lookup_element(counters, :git_subprocesses, 2) == 2
  end

  @tag skip:
         if(Blitz.ProcessExecution.supported?(),
           do: false,
           else: "bounded Git cleanup is unavailable"
         )
  test "absolute literal inventory remains project scoped", %{root: root} do
    project = Path.join(root, "apps/alpha[*]")
    sibling = Path.join(root, "apps/bravo")
    File.mkdir_p!(project)
    File.mkdir_p!(sibling)
    File.write!(Path.join(project, "mix.exs"), "# project")
    File.write!(Path.join(project, "deleted.ex"), "tracked")
    File.write!(Path.join(sibling, "other.ex"), "outside scope")
    Fixture.init_git!(root)
    File.rm!(Path.join(project, "deleted.ex"))
    name = "untracked with\tand\nnewline.ex"
    File.write!(Path.join(project, name), "new input")
    commit = String.trim(git!(root, ["rev-parse", "HEAD"]))
    git!(root, ["update-index", "--add", "--cacheinfo", "160000,#{commit},apps/bravo/vendor"])

    assert {:ok, files} = Git.files(project)
    assert files == Enum.sort(["mix.exs", "deleted.ex", name])
    assert {:unknown, :undeclared_gitlink} = Git.files(root)
    assert FileFingerprint.project(project, ".").entries["deleted.ex"].status == :missing
  end

  @tag skip:
         if(Blitz.ProcessExecution.supported?(),
           do: false,
           else: "bounded Git cleanup is unavailable"
         )
  test "inventory rejects an effective Git worktree outside the requested root", %{root: root} do
    Fixture.init_git!(root)
    unrelated = Fixture.temporary!("unrelated-worktree")
    File.write!(Path.join(unrelated, "other.ex"), "unrelated content")
    Fixture.init_git!(unrelated)
    executable = System.find_executable("git")

    runner = fn cwd, args ->
      Probe.capture(executable, ["-C", cwd | args], cwd,
        env: [{"GIT_DIR", Path.join(unrelated, ".git")}, {"GIT_WORK_TREE", unrelated}]
      )
    end

    assert {:unknown, _reason} = Git.files(root, runner: runner)
  end

  test "combined inventory rejects conflicts and malformed records", %{root: root} do
    File.mkdir_p!(Path.join(root, ".git"))
    object = String.duplicate("a", 40)

    for {bytes, reason} <- [
          {"M 100644 #{object} 1\tconflict\0", :unmerged_git_index},
          {"H invalid\0", :malformed_git_index},
          {"? ../escape\0", :malformed_git_path},
          {"? unterminated", :unterminated_git_index}
        ] do
      runner = fn _root, ["--literal-pathspecs", "ls-files" | _args] -> {:ok, bytes} end

      assert {:unknown, ^reason} = Git.files(root, runner: runner)
    end
  end

  test "failed Git inspection never becomes known nonrepo", %{root: root} do
    File.mkdir_p!(Path.join(root, ".git"))
    assert {:unknown, _} = Git.discovery(root, runner: fn _, _ -> {:unknown, :unavailable} end)
    assert Git.metadata(root, runner: fn _, _ -> {:unknown, :unavailable} end).repo? == nil
  end

  test "a tree without a repository marker needs no Git probe, and a new marker is observed",
       %{root: root} do
    runner = fn _, _ -> flunk("Git discovery launched without a repository marker") end
    assert {:ok, :nonrepo} = Git.discovery(root, runner: runner)

    git!(root, ["init"])
    assert {:ok, {:repo, _}} = Git.discovery(root)
  end

  test "malformed NUL output fails closed" do
    assert {:unknown, _} = Git.parse_paths("missing terminator")
    assert {:ok, ["a\nb", "quoted\"name"]} = Git.parse_paths("a\nb\0quoted\"name\0")
    assert {:unknown, _} = Git.parse_status("garbled\0")
  end

  test "a declared glob traversal failure is unknown instead of empty", %{root: root} do
    File.write!(Path.join(root, "mix.exs"), "# project")

    validator = fn _root, _prefix, _opts, _counters ->
      {:unknown, {:declared_pattern_traversal, :eacces}}
    end

    state =
      FileFingerprint.project(root, ".",
        format_patterns: ["ignored/**/*.ex"],
        glob_validator: validator
      )

    assert state.status == :unknown
    assert state.reason == {:declared_pattern_traversal, :eacces}
    assert is_nil(state.files_hash)
  end
end
