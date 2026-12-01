defmodule Blitz.TestSupport.ImpactFixture do
  @moduledoc false

  alias Blitz.Command
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestSupport.Fixture

  @runner [announce?: false, emit_output?: false, budget: [cpu: 1]]

  def project!(root, app, deps \\ "[]") do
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

  def workspace(root) do
    # Shell fixtures explicitly model compile without changing its source inputs.
    [
      root: root,
      projects: ["."],
      tasks: [
        deps_get: [args: ["deps.get"], read_only?: true],
        compile: [args: ["compile"], read_only?: true]
      ]
    ]
  end

  def without_preflight(config) do
    Keyword.update!(config, :tasks, fn tasks ->
      Enum.map(tasks, fn {name, task} -> {name, Keyword.put(task, :preflight?, false)} end)
    end)
  end

  def options(script) do
    [
      runner: @runner,
      command_mapper: fn command -> %{command | command: "sh", args: ["-c", script]} end
    ]
  end

  def git!(root, args), do: Fixture.git!(root, args)

  def decision(workspace, task, project_path, opts) do
    workspace
    |> Impact.plan(task, [], opts)
    |> decision_for(task, project_path)
  end

  def baseline_decision(workspace, task, project_path, opts \\ []) do
    decision(
      workspace,
      task,
      project_path,
      Keyword.put_new(opts, :command_mapper, &noop_command/1)
    )
  end

  def decision_for(plan, task, project_path) do
    plan.stages
    |> Enum.find(&(&1.task == task))
    |> Map.fetch!(:decisions)
    |> Enum.find(&(&1.command.id == project_path))
  end

  def workspace_config(root) do
    [
      root: root,
      projects: [".", "apps/*"],
      tasks: [
        # The shell mappers in these fixtures model each named task's input
        # profile and only write excluded test logs, not validation inputs.
        deps_get: [args: ["deps.get"], read_only?: true],
        format: [args: ["format", "--check-formatted"], read_only?: true],
        compile: [args: ["compile"], read_only?: true],
        test: [args: ["test"], read_only?: true],
        credo: [args: ["credo"], read_only?: true],
        dialyzer: [args: ["dialyzer"], read_only?: true],
        docs: [args: ["docs"], read_only?: true]
      ]
    ]
  end

  def with_tmp_workspace(fun), do: Fixture.with_dir(fun)

  def create_mix_project!(workspace_root, relative_path, opts \\ []) do
    project_root =
      case relative_path do
        "." -> workspace_root
        path -> Path.join(workspace_root, path)
      end

    File.mkdir_p!(Path.join(project_root, "lib"))

    deps = Keyword.get(opts, :deps, "[]")
    version = Keyword.get(opts, :version, "0.1.0")

    File.write!(
      Path.join(project_root, "mix.exs"),
      mix_project_source(relative_path, deps, version)
    )

    if readme = Keyword.get(opts, :readme) do
      File.write!(Path.join(project_root, "README.md"), readme)
    end

    File.write!(Path.join(project_root, "lib/#{app_slug(relative_path)}.ex"), """
    defmodule #{module_name(relative_path)} do
      def ok?, do: true
    end
    """)
  end

  def mix_project_source(relative_path, deps, version) do
    """
    defmodule #{module_name(relative_path)}.MixProject do
      use Mix.Project

      def project do
        [
          app: :#{app_slug(relative_path)},
          version: "#{version}",
          elixir: "~> 1.18",
          deps: #{deps}
        ]
      end
    end
    """
  end

  def create_test_file!(workspace_root, relative_path, assertion) do
    project_root = Path.join(workspace_root, relative_path)
    File.mkdir_p!(Path.join(project_root, "test"))

    File.write!(Path.join(project_root, "test/#{app_slug(relative_path)}_test.exs"), """
    defmodule #{module_name(relative_path)}Test do
      use ExUnit.Case, async: true

      test "sample" do
        #{assertion}
      end
    end
    """)
  end

  def seed_clean_baseline!(workspace, task_specs \\ ci_task_specs(), opts \\ []) do
    opts =
      opts
      |> Keyword.put_new(:command_mapper, &noop_command/1)
      |> Keyword.put_new(:runner, announce?: false, emit_output?: false)

    Impact.run_many!(workspace, task_specs, opts)
  end

  def noop_command(%Command{} = command),
    do: %Command{command | command: "sh", args: ["-c", "true"]}

  def init_git!(root) do
    git!(root, ["init"])
    git!(root, ["add", "."])

    git!(root, [
      "-c",
      "user.email=test@example.com",
      "-c",
      "user.name=Test User",
      "commit",
      "-m",
      "initial"
    ])
  end

  defp ci_task_specs do
    [
      {:deps_get, []},
      {:format, []},
      {:compile, []},
      {:test, []},
      {:credo, []},
      {:dialyzer, []},
      {:docs, []}
    ]
  end

  defp module_name(relative_path) do
    relative_path
    |> String.replace(".", "root")
    |> String.split(~r/[^a-zA-Z0-9]+/u, trim: true)
    |> Enum.map_join(&String.capitalize/1)
  end

  defp app_slug(relative_path) do
    relative_path
    |> String.replace(".", "root")
    |> String.replace(~r/[^a-zA-Z0-9]+/u, "_")
    |> String.trim("_")
    |> String.downcase()
  end
end
