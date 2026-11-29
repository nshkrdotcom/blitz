defmodule Blitz.TestSupport.WorkspaceFixture do
  @moduledoc false

  alias Blitz.MixWorkspace
  alias Blitz.TestSupport.Fixture

  def workspace_config(root, overrides \\ []) do
    config = [
      root: root,
      projects: [".", "apps/*"],
      tasks: [
        deps_get: [args: ["deps.get"], preflight?: false],
        format: [args: ["format"]],
        compile: [args: ["compile", "--warnings-as-errors"]],
        test: [args: ["test"], mix_env: "test", color: true],
        credo: [args: ["credo"]],
        dialyzer: [args: ["dialyzer", "--force-check"]],
        docs: [args: ["docs"]]
      ]
    ]

    Keyword.merge(config, overrides)
  end

  def ansi_workspace(root) do
    create_mix_project!(root, ".", tests?: true)

    File.write!(
      Path.join(root, "mix.exs"),
      ~S|IO.puts(:stderr, "\e[33mansi probe\e[0m")| <> "\n",
      [:append]
    )

    workspace_config(root,
      projects: ["."],
      tasks: [test: [args: ["test"], mix_env: "test", env: Fixture.child_env()]]
    )
  end

  def with_ansi(enabled?, fun) do
    previous = Application.fetch_env(:elixir, :ansi_enabled)
    Application.put_env(:elixir, :ansi_enabled, enabled?)

    try do
      fun.()
    after
      case previous do
        {:ok, value} -> Application.put_env(:elixir, :ansi_enabled, value)
        :error -> Application.delete_env(:elixir, :ansi_enabled)
      end
    end
  end

  def test_database_env(%{project_path: project_path}) do
    [
      {"PGDATABASE",
       MixWorkspace.hashed_project_name("workspace_test", project_path, max_bytes: 63)}
    ]
  end

  def with_tmp_workspace(fun), do: Fixture.with_directory("workspace", fun)

  def create_mix_project!(workspace_root, relative_path, opts \\ []) do
    project_root =
      case relative_path do
        "." -> workspace_root
        path -> Path.join(workspace_root, path)
      end

    File.mkdir_p!(Path.join(project_root, "lib"))
    File.write!(Path.join(project_root, "mix.exs"), mix_project_source(relative_path))

    if Keyword.get(opts, :tests?, false) do
      app_slug = app_slug(relative_path)
      module_name = module_name(relative_path)

      File.mkdir_p!(Path.join(project_root, "test"))
      File.write!(Path.join(project_root, "test/test_helper.exs"), "ExUnit.start()\n")

      File.write!(
        Path.join(project_root, "test/#{app_slug}_test.exs"),
        """
        defmodule #{module_name}.WorkspaceTest do
          use ExUnit.Case, async: true

          test "passes" do
            assert 1 + 1 == 2
          end
        end
        """
      )
    end

    if Keyword.get(opts, :mix_lock?, false) do
      File.write!(Path.join(project_root, "mix.lock"), "%{}\n")
    end

    if Keyword.get(opts, :deps?, false) do
      File.mkdir_p!(Path.join(project_root, "deps"))
    end
  end

  defp mix_project_source(relative_path) do
    module_name = module_name(relative_path)
    app_slug = app_slug(relative_path)

    """
    defmodule #{module_name}.MixProject do
      use Mix.Project

      def project do
        [
          app: :#{app_slug},
          version: "0.1.0",
          elixir: "~> 1.18",
          deps: []
        ]
      end
    end
    """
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
