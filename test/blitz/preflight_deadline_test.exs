defmodule Blitz.PreflightDeadlineTest do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.ImpactFixture

  alias Blitz.MixWorkspace
  alias Blitz.MixWorkspace.DependencyState
  alias Blitz.TestSupport.Fixture

  setup context do
    Fixture.setup_dir(context)
  end

  @tag :private_dir
  @tag :slow
  test "all selected projects share one initial discovery budget", %{tmp_dir: root} do
    for app <- ["first", "second", "third"] do
      project_root = Path.join(root, app)
      project!(project_root, app)
      marker = Path.join(project_root, "inspected")

      File.write!(
        Path.join(project_root, "mix.exs"),
        """
        File.touch!(#{inspect(marker)})
        receive do
          :continue -> :ok
        end
        """,
        [:append]
      )
    end

    config =
      MixWorkspace.load!(
        root: root,
        projects: ["first", "second", "third"],
        tasks: [compile: [args: ["compile"]]]
      )

    deadline = DependencyState.deadline(5_000)

    assert [%{task: :compile, commands: commands}] =
             MixWorkspace.plan_until(
               config,
               :compile,
               [],
               deadline,
               MixWorkspace.project_paths(config),
               inspect?: true
             )

    assert Enum.map(commands, & &1.id) == ["first", "second", "third"]
    assert File.exists?(Path.join(root, "first/inspected"))
    refute File.exists?(Path.join(root, "second/inspected"))
    refute File.exists?(Path.join(root, "third/inspected"))
  end
end
