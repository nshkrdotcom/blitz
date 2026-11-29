defmodule Blitz.TestSupport.StateFixture do
  @moduledoc false

  import ExUnit.Assertions
  alias Blitz.Command
  alias Blitz.MixWorkspace.{Impact, MixInspector}
  alias Blitz.TestState.Store
  alias Blitz.TestSupport.{Fixture, ObservationFixture}

  def planned_decisions(config, task, internal \\ []) do
    plan(config, task, [], internal).stages
    |> Enum.flat_map(& &1.decisions)
    |> Enum.filter(&(&1.task == task and &1.occurrence?))
    |> Map.new(&{&1.command.id, &1.decision})
  end

  def decision(config, task, project, opts \\ [], internal \\ []) do
    plan(config, task, opts, internal).stages
    |> Enum.flat_map(& &1.decisions)
    |> Enum.find(&(&1.task == task and &1.command.id == project and &1.occurrence?))
  end

  def seed!(config, tasks, internal \\ []) do
    decisions =
      Enum.flat_map(tasks, fn task ->
        plan(config, task, [], internal).stages
        |> Enum.flat_map(& &1.decisions)
        |> Enum.filter(& &1.occurrence?)
      end)

    Store.with_owner(Store.new(config[:root]), fn store ->
      Enum.each(decisions, fn item ->
        assert is_binary(item.task_state_hash), inspect(item)

        Store.record!(
          store,
          Map.merge(Impact.expected_identity(item), %{
            status: "passed",
            reusable: true,
            exit_code: 0,
            duration_ms: 0,
            output_tail: []
          })
        )
      end)
    end)
  end

  def policy_fixture(root, graph) do
    [
      inspector: ObservationFixture.inspector(root, graph),
      provider: ObservationFixture.provider()
    ]
  end

  # Exact-identity fixtures explicitly supply a real observation. Public cold
  # advisory plans intentionally never start an inspector.
  defp plan(config, task, opts, []) do
    inspector = fn command, options ->
      MixInspector.inspect(command, Keyword.delete(options, :cached_only?))
    end

    Impact.plan_internal!(config, task, [], opts, inspector: inspector)
  end

  defp plan(config, task, opts, internal),
    do: Impact.plan_internal!(config, task, [], opts, internal)

  def noop(%Command{} = command), do: %{command | command: "sh", args: ["-c", "true"]}

  def flush_mapped do
    receive do
      {:mapped, _} -> flush_mapped()
    after
      0 -> :ok
    end
  end

  def workspace(fun) do
    Fixture.with_directory("state", fn root ->
      create_project(root, ".")

      config = [
        root: root,
        projects: ["."],
        tasks: [
          deps_get: [args: ["deps.get"], preflight?: false],
          format: [args: ["format", "--check-formatted"], preflight?: false],
          compile: [args: ["compile"], preflight?: false],
          test: [args: ["test"], mix_env: "test", preflight?: false],
          credo: [args: ["credo"], preflight?: false],
          dialyzer: [args: ["dialyzer"], preflight?: false],
          docs: [args: ["docs"], preflight?: false]
        ]
      ]

      config = Keyword.update!(config, :tasks, &with_child_env/1)
      fun.(root, config)
    end)
  end

  defp with_child_env(tasks) do
    Enum.map(tasks, fn {task, opts} ->
      {task, Keyword.put_new(opts, :env, Fixture.child_env())}
    end)
  end

  def read_only_tasks(config, tasks) do
    Keyword.update!(config, :tasks, fn configured ->
      Enum.map(configured, fn {task, opts} ->
        {task, if(task in tasks, do: Keyword.put(opts, :read_only?, true), else: opts)}
      end)
    end)
  end

  def put_task(config, task, value) do
    value = Keyword.put_new(value, :env, Fixture.child_env())
    Keyword.update!(config, :tasks, &Keyword.put(&1, task, value))
  end

  def create_project(root, relative, deps \\ "[]") do
    path = Path.expand(relative, root)
    name = if relative == ".", do: "sample", else: Path.basename(relative)
    File.mkdir_p!(Path.join(path, "lib"))
    File.mkdir_p!(Path.join(path, "test"))
    File.write!(Path.join(path, "mix.exs"), project_source(name, deps, "0.1.0"))
    File.write!(Path.join(path, "mix.lock"), "%{}\n")

    File.write!(
      Path.join(path, "lib/sample.ex"),
      "defmodule #{Macro.camelize(name)} do\n  def value, do: 1\nend\n"
    )

    File.write!(Path.join(path, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(
      Path.join(path, "test/sample_test.exs"),
      "defmodule #{Macro.camelize(name)}Test do\n  use ExUnit.Case\n  test \"ok\", do: assert(true)\nend\n"
    )

    File.write!(Path.join(path, "README.md"), "# #{name}\n")
  end

  def project_source(name, deps, version) do
    """
    defmodule #{Macro.camelize(name)}.MixProject do
      use Mix.Project
      def project, do: [app: :#{name}, version: "#{version}", elixir: "~> 1.18", deps: #{deps}]
    end
    """
  end

  defdelegate init_git(root), to: Fixture, as: :init_git!
end
