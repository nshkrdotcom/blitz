defmodule Blitz.ImpactSafetyTest do
  use ExUnit.Case, async: false

  alias Blitz.MixWorkspace
  alias Blitz.MixWorkspace.{DependencyState, Impact, ProjectState}
  alias Blitz.TestState.Store

  @runner [announce?: false, emit_output?: false, budget: [cpu: 1]]

  @tag :tmp_dir
  test "automatic historical evidence survives A to B to A", %{tmp_dir: root} do
    project!(root, "demo")
    source = Path.join(root, "lib/demo.ex")
    original = File.read!(source)
    workspace = workspace(root)
    opts = options("true")

    assert %{selected: 1, skipped: 0} = Impact.run!(workspace, :compile, [], opts)
    assert %{selected: 0, skipped: 1} = Impact.run!(workspace, :compile, [], opts)
    File.write!(source, original <> "\n# changed\n")
    assert %{selected: 1, skipped: 0} = Impact.run!(workspace, :compile, [], opts)
    File.write!(source, original)
    assert %{selected: 0, skipped: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :tmp_dir
  test "a forced failed attempt revokes the exact pass and the clean manifest", %{tmp_dir: root} do
    project!(root, "demo")
    git!(root, ["init"])
    git!(root, ["add", "."])
    git!(root, ["-c", "user.name=Blitz", "-c", "user.email=blitz@example.test", "commit", "-m", "fixture"])
    workspace = workspace(root)
    opts = options("test ! -f .blitz/fail")

    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
    assert %{selected: 0, fast_skipped?: true} = Impact.run!(workspace, :compile, [], opts)
    File.touch!(Path.join(root, ".blitz/fail"))
    assert_raise Blitz.Error, fn -> Impact.run!(workspace, :compile, [], Keyword.put(opts, :force, true)) end
    File.rm!(Path.join(root, ".blitz/fail"))
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :tmp_dir
  test "a successful command with changing inputs cannot publish its prior or final state", %{tmp_dir: root} do
    project!(root, "demo")
    workspace = workspace(root)
    opts = options("printf '# change\\n' >> lib/demo.ex")
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :tmp_dir
  test "missing declared outputs prevent historical skips", %{tmp_dir: root} do
    project!(root, "demo")
    workspace = Keyword.put(workspace(root), :tasks,
      [compile: [args: ["compile"], required_outputs: ["_build/proof"]]])
    opts = options("mkdir -p _build; touch _build/proof")

    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
    assert %{selected: 0, skipped: 1} = Impact.run!(workspace, :compile, [], opts)
    File.rm!(Path.join(root, "_build/proof"))
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :tmp_dir
  test "transitive path inputs are discovered without a consumer graph", %{tmp_dir: root} do
    project!(root, "demo", ~s([{:middle, path: "apps/middle"}]))
    project!(Path.join(root, "apps/middle"), "middle", ~s([{:leaf, path: "../leaf"}]))
    project!(Path.join(root, "apps/leaf"), "leaf")
    workspace = workspace(root)
    opts = options("true")

    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
    assert %{selected: 0, skipped: 1} = Impact.run!(workspace, :compile, [], opts)
    File.write!(Path.join(root, "apps/leaf/lib/leaf.ex"), "# changed\n", [:append])
    assert %{selected: 1} = Impact.run!(workspace, :compile, [], opts)
  end

  @tag :tmp_dir
  test "ordinary preflight detects a missing transitive locked dependency", %{tmp_dir: root} do
    project!(root, "demo", ~s([{:direct, "~> 1.0"}]))
    File.write!(Path.join(root, "mix.lock"), ~S|%{direct: {:hex, :direct, "1.0.0", "a", [], [{:child, "~> 1.0", [optional: false]}], "hexpm", "b"}, child: {:hex, :child, "1.0.0", "c", [], [], "hexpm", "d"}}|)
    File.mkdir_p!(Path.join(root, "deps/direct"))
    assert [%{task: :deps_get}, %{task: :compile}] = MixWorkspace.plan(workspace(root), :compile)
    File.mkdir_p!(Path.join(root, "deps/child"))
    assert [%{task: :compile}] = MixWorkspace.plan(workspace(root), :compile)
  end

  @tag :tmp_dir
  test "dynamic project discovery does not evaluate project code in the coordinator", %{tmp_dir: root} do
    key = {__MODULE__, :isolated_discovery}
    :persistent_term.erase(key)
    project!(root, "demo")
    path = Path.join(root, "mix.exs")
    File.write!(path, File.read!(path) <> "\n:persistent_term.put(#{inspect(key)}, true)\n")
    [%{commands: [command]}] = MixWorkspace.plan(workspace(root), :compile)
    assert {:ok, %{declarations: []}} = DependencyState.observe(root, command)
    refute :persistent_term.get(key, false)
  end

  @tag :tmp_dir
  test "invalid lock expressions are not executed or treated as empty dependency lists", %{tmp_dir: root} do
    path = Path.join(root, "mix.lock")
    File.write!(path, ~s(File.write!("#{Path.join(root, "unexpected")}", "bad"); %{}))
    assert :unknown = DependencyState.read_lock(path)
    refute File.exists?(Path.join(root, "unexpected"))
  end

  @tag :tmp_dir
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

  defp project!(root, app, deps \\ "[]") do
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "mix.exs"), """
    defmodule #{Macro.camelize(app)}.MixProject do
      use Mix.Project
      def project do
        [app: :#{app}, version: "0.1.0", deps: #{deps}]
      end
    end
    """)
    File.write!(Path.join(root, "lib/#{app}.ex"), "# fixture\n")
  end

  defp workspace(root) do
    [root: root, projects: ["."], tasks: [deps_get: [args: ["deps.get"]], compile: [args: ["compile"]]]]
  end

  defp options(script) do
    [runner: @runner, command_mapper: fn command -> %{command | command: "sh", args: ["-c", script]} end]
  end

  defp git!(root, args) do
    {output, status} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    assert status == 0, output
  end
end
