defmodule Blitz.TestSupport.AcquisitionFixture do
  @moduledoc false

  alias Blitz.TestSupport.Fixture

  def tasks(summary), do: Enum.map(summary.executed_results, & &1.task)

  def fixture(fun), do: fixture([:remote], fun)

  def fixture(options, fun) do
    base = Fixture.directory!("acquisition with spaces")
    root = Path.join(base, "consumer")
    remote = Path.join(base, "remote")
    File.mkdir_p!(Path.join(root, "test"))

    try do
      deps = if :remote in options, do: remote_dependency(remote), else: "[]"
      File.write!(Path.join(root, "mix.exs"), project_source(deps))
      File.write!(Path.join(root, "test/test_helper.exs"), "ExUnit.start()\n")

      assertion = if :remote in options, do: "LocalDependency.value() == 42", else: "1 + 1 == 2"

      File.write!(Path.join(root, "test/actual_test.exs"), """
      defmodule ActualTest do
        use ExUnit.Case
        test "actual dependency", do: assert(#{assertion})
      end
      """)

      config = [
        root: root,
        projects: ["."],
        tasks: [
          deps_get: [args: ["deps.get"], preflight?: false, env: Fixture.child_env()],
          compile: [
            args: ["compile", "--warnings-as-errors"],
            mix_env: "test",
            env: Fixture.child_env()
          ],
          test: [args: ["test", "--seed", "0"], mix_env: "test", env: Fixture.child_env()]
        ]
      ]

      fun.(root, config)
    after
      File.rm_rf!(base)
    end
  end

  def project_source(deps, app \\ :acquisition_consumer) do
    """
    defmodule AcquisitionConsumer.MixProject do
      use Mix.Project
      def project, do: [app: #{inspect(app)}, version: "0.1.0", deps: #{deps}]
    end
    """
  end

  defp remote_dependency(remote) do
    File.mkdir_p!(Path.join(remote, "lib"))

    File.write!(Path.join(remote, "mix.exs"), """
    defmodule LocalDependency.MixProject do
      use Mix.Project
      def project, do: [app: :local_dependency, version: "0.1.0", deps: []]
    end
    """)

    File.write!(
      Path.join(remote, "lib/local_dependency.ex"),
      "defmodule LocalDependency do\n  def value, do: 42\nend\n"
    )

    Fixture.init_git!(remote)

    commit = Fixture.git!(remote, ["rev-parse", "HEAD"]) |> String.trim()
    "[{:local_dependency, git: #{inspect(remote)}, ref: #{inspect(commit)}}]"
  end
end
