defmodule Blitz.ImpactDeadlineTest do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.ImpactFixture

  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestSupport.Fixture

  setup context do
    Fixture.setup_dir(context)
  end

  @tag :private_dir
  @tag :slow
  test "dynamic discovery is bounded even when project evaluation never returns", %{tmp_dir: root} do
    project!(root, "demo")
    marker = Path.join(root, "inspection-started")

    File.write!(
      Path.join(root, "mix.exs"),
      """
      File.touch!(#{inspect(marker)})
      receive do
          :continue -> :ok
        end
      """,
      [:append]
    )

    ordinary = without_preflight(workspace(root))
    plan = Impact.plan(ordinary, :compile, [], runner: [timeout: 5_000, emit_output?: false])
    assert File.exists?(marker)
    [%{decisions: [decision]}] = plan.stages
    assert decision.decision == :run
    refute decision.known?
    refute decision.reusable?
  end
end
