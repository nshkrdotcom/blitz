Code.require_file("fixture.exs", __DIR__)

defmodule Blitz.Examples.Workspace do
  alias Blitz.Examples.Fixture
  alias Blitz.MixWorkspace
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestState.Store

  def run do
    root = Path.join(System.tmp_dir!(), "blitz workspace #{System.unique_integer([:positive])}")
    source = Path.expand("..", __DIR__)

    try do
      fixture = Fixture.create!(root, source)
      Fixture.command!("mix", ["deps.get"], cd: root)
      Fixture.command!("mix", ["blitz.workspace", "compile", "--no-blitz-announce"], cd: root)
      quiet = [announce?: false, emit_output?: false]
      config = fixture.config
      :ok = MixWorkspace.run!(config, :test, ["--seed", "0"], quiet)
      specs = [:deps_get, :format, :compile, :test]
      cold = Impact.run_many!(config, specs, force: true, runner_opts: quiet)

      require!(
        length(cold) == 4 and Enum.all?(cold, &(&1.selected == 2)),
        "forced pipeline did not execute every task"
      )

      warm = Impact.run_many!(config, specs, runner_opts: quiet)

      require!(
        length(warm) == 4 and Enum.all?(warm, &(&1.skipped == 2 and &1.selected == 0)),
        "warm exact evidence was not reused"
      )

      store = Store.new(root)
      before_dry = Fixture.snapshot(store.root)
      Impact.run_many!(config, specs, dry_run: true, runner_opts: quiet)
      require!(Fixture.snapshot(store.root) == before_dry, "dry-run mutated evidence")
      require!(not File.exists?(Path.join(store.root, ".owner")), "dry-run left an owner marker")

      File.write!(Path.join(root, "apps/alpha/README.md"), "\nDocumentation edit.\n", [:append])
      docs_only = Impact.run!(config, :test, [], runner_opts: quiet)

      require!(
        docs_only.skipped == 2,
        "documentation-only edit invalidated standard test evidence"
      )

      File.write!(
        Path.join(root, "apps/alpha/lib/alpha.ex"),
        "\n# Local implementation input changed.\n",
        [:append]
      )

      changed = Impact.run!(config, :test, [], runner_opts: quiet)

      require!(
        changed.selected == 1 and changed.skipped == 1,
        "an independent project was unnecessarily revalidated"
      )

      File.write!(
        Path.join(root, "apps/bravo/lib/bravo.ex"),
        "\n# Dependency implementation input changed.\n",
        [:append]
      )

      transitive = Impact.run!(config, :test, [], runner_opts: quiet)
      require!(transitive.selected == 2, "path dependency edit did not propagate")

      deps =
        config
        |> MixWorkspace.command_env("apps/alpha", :test)
        |> Map.new()
        |> Map.fetch!("MIX_DEPS_PATH")

      checkout = Path.join(deps, "fixture_remote")
      require!(File.dir?(checkout), "local Git dependency did not materialize")
      File.rm_rf!(checkout)
      restored = Impact.run!(config, :test, [], runner_opts: quiet)
      require!(File.dir?(checkout), "cached test suppressed required dependency acquisition")

      require!(
        Enum.any?(restored.executed_results, &(&1.task == "deps_get")),
        "missing checkout did not execute a real preflight"
      )

      Fixture.command!(
        "mix",
        ["blitz.workspace", "test", "--no-blitz-announce", "--", "--seed", "0"],
        cd: root
      )

      Fixture.command!(
        "mix",
        ["blitz.workspace.impact", "--dry-run", "test", "--explain", "--", "--seed", "0"],
        cd: root
      )

      Fixture.command!(
        "mix",
        ["blitz.workspace.impact", "test", "--force", "--no-blitz-announce", "--", "--seed", "0"],
        cd: root
      )

      check_failed_validation!(config, root, quiet)

      IO.puts(
        "Workspace example passed: real Mix, exact warm evidence, selective edits and restored dependency checkout"
      )
    after
      File.rm_rf!(root)
    end
  end

  defp check_failed_validation!(config, root, quiet) do
    path = Path.join(root, "apps/alpha/test/alpha_test.exs")
    original = File.read!(path)
    File.write!(path, String.replace(original, "== 42", "== -1"))

    try do
      Enum.each([true, false], fn force ->
        try do
          Impact.run!(config, :test, [], force: force, runner_opts: quiet)
          raise "failed validation was incorrectly reused as a pass"
        rescue
          _error in Blitz.Error -> :ok
        end
      end)
    after
      File.write!(path, original)
    end
  end

  defp require!(true, _message), do: :ok
  defp require!(false, message), do: raise(message)
end

Blitz.Examples.Workspace.run()
