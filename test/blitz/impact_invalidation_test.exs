defmodule Blitz.ImpactInvalidationTest do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.ImpactFixture
  import ExUnit.CaptureIO

  alias Blitz.MixWorkspace.Impact

  test "dirty README with verified baseline coverage skips non-doc tasks" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo", readme: "# Demo\n\nBefore\n")
      init_git!(root)

      workspace = workspace_config(root)
      seed_clean_baseline!(workspace)

      File.write!(Path.join(root, "apps/demo/README.md"), "# Demo\n\nAfter\n")

      for task <- [:deps_get, :format, :compile, :test, :credo, :dialyzer] do
        task_decision = baseline_decision(workspace, task, "apps/demo")
        assert task_decision.decision == :skip
        assert task_decision.reason =~ "baseline"
      end

      docs_decision = baseline_decision(workspace, :docs, "apps/demo")
      assert docs_decision.decision == :run
      assert docs_decision.reason =~ "README.md"
    end)
  end

  test "decisions expose exact, clean baseline, impacted, and missing baseline sources" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo", readme: "# Demo\n\nBefore\n")
      init_git!(root)

      workspace = workspace_config(root)
      seed_clean_baseline!(workspace, [{:compile, []}, {:docs, []}])

      File.write!(Path.join(root, "apps/demo/README.md"), "# Demo\n\nAfter\n")

      compile_decision = baseline_decision(workspace, :compile, "apps/demo")
      assert compile_decision.decision == :skip
      assert compile_decision.coverage_source == :clean_baseline
      assert compile_decision.reason == "clean baseline passed; not impacted"

      docs_decision = baseline_decision(workspace, :docs, "apps/demo")
      assert docs_decision.decision == :run
      assert docs_decision.coverage_source == :impacted
      assert docs_decision.reason =~ "apps/demo/README.md"
    end)

    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo", readme: "# Demo\n")
      init_git!(root)

      workspace = workspace_config(root)
      File.write!(Path.join(root, "apps/demo/README.md"), "# Demo\n\nChanged\n")

      compile_decision = baseline_decision(workspace, :compile, "apps/demo")
      assert compile_decision.decision == :run
      assert compile_decision.coverage_source == :missing_clean_baseline
      assert compile_decision.reason == "missing clean baseline coverage"
    end)
  end

  test "dirty source file selects owner and reverse dependents but skips unrelated baseline projects" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/alpha")
      create_mix_project!(root, "apps/bravo", deps: ~s([{:apps_alpha, path: "../alpha"}]))
      create_mix_project!(root, "apps/charlie")
      init_git!(root)

      workspace = workspace_config(root)
      seed_clean_baseline!(workspace, [{:deps_get, []}, {:compile, []}])

      File.write!(Path.join(root, "apps/alpha/lib/apps_alpha.ex"), """
      defmodule AppsAlpha do
        def ok?, do: :changed
      end
      """)

      compile_plan = Impact.plan(workspace, :compile, [], command_mapper: &noop_command/1)
      assert decision_for(compile_plan, :compile, "apps/alpha").decision == :run
      assert decision_for(compile_plan, :compile, "apps/bravo").decision == :run

      deps_plan = Impact.plan(workspace, :deps_get, [], command_mapper: &noop_command/1)

      for project <- ["apps/alpha", "apps/bravo", "apps/charlie"] do
        deps_get_decision = decision_for(deps_plan, :deps_get, project)
        assert deps_get_decision.decision == :skip
        assert deps_get_decision.reason =~ "baseline"
      end

      charlie_decision = decision_for(compile_plan, :compile, "apps/charlie")
      assert charlie_decision.decision == :skip
      assert charlie_decision.reason =~ "baseline"
    end)
  end

  test "dirty test file selects only owner test surface with baseline coverage" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo")
      create_test_file!(root, "apps/demo", "assert true\n")
      init_git!(root)

      workspace = workspace_config(root)
      seed_clean_baseline!(workspace)

      create_test_file!(root, "apps/demo", "assert 1 == 1\n")

      assert baseline_decision(workspace, :format, "apps/demo").decision == :run
      assert baseline_decision(workspace, :test, "apps/demo").decision == :run
      assert baseline_decision(workspace, :credo, "apps/demo").decision == :run

      for task <- [:deps_get, :compile, :dialyzer, :docs] do
        task_decision = baseline_decision(workspace, task, "apps/demo")
        assert task_decision.decision == :skip
        assert task_decision.reason =~ "baseline"
      end
    end)
  end

  test "dirty mix.exs recomputes graph and selects owner plus reverse dependents" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/alpha")
      create_mix_project!(root, "apps/bravo", deps: ~s([{:apps_alpha, path: "../alpha"}]))
      create_mix_project!(root, "apps/charlie")
      init_git!(root)

      workspace = workspace_config(root)
      seed_clean_baseline!(workspace, [{:compile, []}])

      File.write!(
        Path.join(root, "apps/alpha/mix.exs"),
        mix_project_source("apps/alpha", "[]", "0.1.1")
      )

      plan = Impact.plan(workspace, :compile, [], command_mapper: &noop_command/1)
      assert decision_for(plan, :compile, "apps/alpha").decision == :run
      assert decision_for(plan, :compile, "apps/bravo").decision == :run

      charlie_decision = decision_for(plan, :compile, "apps/charlie")
      assert charlie_decision.decision == :skip
      assert charlie_decision.reason =~ "baseline"
    end)
  end

  test "dirty mix.lock selects dependency-sensitive tasks but not deps_get lock output churn" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo")
      init_git!(root)

      workspace = workspace_config(root)
      seed_clean_baseline!(workspace)

      File.write!(Path.join(root, "apps/demo/mix.lock"), "%{\"jason\": {:hex, :jason}}\n")

      deps_get_decision = baseline_decision(workspace, :deps_get, "apps/demo")
      assert deps_get_decision.decision == :skip
      assert deps_get_decision.reason =~ "baseline"

      assert baseline_decision(workspace, :compile, "apps/demo").decision == :run
      assert baseline_decision(workspace, :test, "apps/demo").decision == :run
      assert baseline_decision(workspace, :dialyzer, "apps/demo").decision == :run
      assert baseline_decision(workspace, :docs, "apps/demo").decision == :run
    end)
  end

  test "workspace invalidator selects every project with explicit reason" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/alpha")
      create_mix_project!(root, "apps/bravo")
      File.mkdir_p!(Path.join(root, "build_support"))
      File.write!(Path.join(root, "build_support/dependency_resolver.exs"), "# resolver\n")
      init_git!(root)

      workspace = workspace_config(root)
      seed_clean_baseline!(workspace)

      File.write!(Path.join(root, "build_support/dependency_resolver.exs"), "# changed\n")

      for task <- [:deps_get, :format, :compile, :test, :credo, :dialyzer, :docs],
          plan = Impact.plan(workspace, task, [], command_mapper: &noop_command/1),
          project <- [".", "apps/alpha", "apps/bravo"] do
        decision = decision_for(plan, task, project)
        assert decision.decision == :run
        assert decision.reason == "workspace configuration changed"
      end
    end)
  end

  test "workspace contract invalidator selects every project with exact entries present" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/alpha")
      create_mix_project!(root, "apps/bravo")
      File.mkdir_p!(Path.join(root, "build_support"))
      File.write!(Path.join(root, "build_support/workspace_contract.exs"), "# contract\n")
      init_git!(root)

      workspace = workspace_config(root)
      seed_clean_baseline!(workspace)

      File.write!(Path.join(root, "build_support/workspace_contract.exs"), "# changed\n")

      for task <- [:deps_get, :format, :compile, :test, :credo, :dialyzer, :docs],
          plan = Impact.plan(workspace, task, [], command_mapper: &noop_command/1),
          project <- [".", "apps/alpha", "apps/bravo"] do
        decision = decision_for(plan, task, project)
        assert decision.decision == :run
        assert decision.coverage_source == :impacted
        assert decision.reason == "workspace configuration changed"
      end
    end)
  end

  test "root mix.exs invalidator selects every project with explicit reason" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/alpha")
      create_mix_project!(root, "apps/bravo")
      init_git!(root)

      workspace = workspace_config(root)
      seed_clean_baseline!(workspace)

      File.write!(
        Path.join(root, "mix.exs"),
        mix_project_source(".", "[]", "0.1.1")
      )

      for task <- [:deps_get, :format, :compile, :test, :credo, :dialyzer, :docs],
          plan = Impact.plan(workspace, task, [], command_mapper: &noop_command/1),
          project <- [".", "apps/alpha", "apps/bravo"] do
        decision = decision_for(plan, task, project)
        assert decision.decision == :run
        assert decision.reason == "workspace configuration changed"
      end
    end)
  end

  test "dry-run output exposes coverage source and missing baseline diagnostics" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo", readme: "# Demo\n\nBefore\n")
      init_git!(root)

      workspace = workspace_config(root)
      seed_clean_baseline!(workspace, [{:compile, []}])

      File.write!(Path.join(root, "apps/demo/README.md"), "# Demo\n\nAfter\n")

      output =
        capture_io(fn ->
          Impact.run!(workspace, :compile, [], dry_run: true, command_mapper: &noop_command/1)
        end)

      assert output =~ "source=clean_baseline"
      assert output =~ "baseline=true"
      assert output =~ "clean baseline passed; not impacted"
    end)

    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo", readme: "# Demo\n")
      init_git!(root)

      workspace = workspace_config(root)
      File.write!(Path.join(root, "apps/demo/README.md"), "# Demo\n\nChanged\n")

      output =
        capture_io(fn ->
          Impact.run!(workspace, :compile, [], dry_run: true, command_mapper: &noop_command/1)
        end)

      assert output =~ "source=missing_clean_baseline"
      assert output =~ "baseline=false"
      assert output =~ "missing clean baseline coverage"
    end)
  end

  test "dirty workspace without baseline runs with missing clean baseline coverage reason" do
    with_tmp_workspace(fn root ->
      create_mix_project!(root, ".")
      create_mix_project!(root, "apps/demo", readme: "# Demo\n")
      init_git!(root)

      workspace = workspace_config(root)
      File.write!(Path.join(root, "apps/demo/README.md"), "# Demo\n\nChanged\n")

      compile_decision = baseline_decision(workspace, :compile, "apps/demo")
      assert compile_decision.decision == :run
      assert compile_decision.reason == "missing clean baseline coverage"
      assert compile_decision.coverage_source == :missing_clean_baseline
    end)
  end
end
