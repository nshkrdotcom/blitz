Code.require_file("../../bench/workload_runner.exs", __DIR__)

defmodule Blitz.BenchmarkWorkloadTest do
  use ExUnit.Case, async: true

  alias Blitz.TestSupport.{Fixture, IsolatedVM}

  setup context do
    Fixture.setup_dir(context)
  end

  import ExUnit.CaptureIO

  alias Blitz.Bench.Workload

  @driver Path.expand("../../bench/workload.exs", __DIR__)
  @runner [announce?: false, emit_output?: false, budget: [cpu: 1]]

  @tag :private_dir
  test "default workspace runs work and rejects options before work", %{tmp_dir: root} do
    config = fixture!(root, ["ok"])

    assert_raise ArgumentError, ~r/:workspace_plan/, fn ->
      run_driver(root, %{config | opts: @runner})
    end

    refute File.exists?(marker(root, "ok"))

    output = run_driver(root, config)
    assert output =~ "WORKLOAD_US="
    assert File.read!(marker(root, "ok")) == "run\n"
  end

  @tag :private_dir
  test "explicit planning honors memory limits and output controls", %{tmp_dir: root} do
    config = fixture!(root, ["ok"]) |> Map.put(:mode, :workspace_plan)
    constrained = Keyword.put(@runner, :budget, cpu: 1, memory_mib: 1)

    assert_raise Blitz.Error, fn ->
      run_driver(root, %{config | opts: constrained})
    end

    refute File.exists?(marker(root, "ok"))

    output = run_driver(root, %{config | opts: @runner})
    assert File.read!(marker(root, "ok")) == "run\n"
    assert output =~ "WORKLOAD_RESULT"
    assert output =~ "workload-output"
    refute output =~ "ok | workload-output"
    refute output =~ "==> ok:"
  end

  @tag :private_dir
  test "explicit planning defaults to fail-fast and honors false", %{tmp_dir: root} do
    config = fixture!(root, ["fail", "ok"]) |> Map.put(:mode, :workspace_plan)

    assert_raise Blitz.Error, fn -> run_driver(root, %{config | opts: @runner}) end
    assert File.exists?(marker(root, "fail"))
    refute File.exists?(marker(root, "ok"))

    assert_raise Blitz.Error, fn ->
      run_driver(root, %{config | opts: Keyword.put(@runner, :fail_fast?, false)})
    end

    assert File.read!(marker(root, "ok")) == "run\n"
  end

  @tag :private_dir
  test "every workload mode rejects malformed option structures before execution", %{
    tmp_dir: root
  } do
    config = fixture!(root, ["ok"])

    for mode <- [:raw, :workspace, :workspace_plan, :impact], opts <- [%{}, nil, [1], "bad"] do
      assert_raise ArgumentError, ~r/opts must be a keyword list/, fn ->
        run_driver(root, %{config | mode: mode, opts: opts})
      end
    end

    refute File.exists?(marker(root, "ok"))
  end

  @tag :private_dir
  test "unknown Impact benchmark options fail before work", %{tmp_dir: root} do
    config = fixture!(root, ["ok"]) |> Map.put(:mode, :impact)

    assert_raise ArgumentError, fn ->
      run_driver(root, %{config | opts: [not_an_option: true]})
    end

    refute File.exists?(marker(root, "ok"))
  end

  @tag :private_dir
  test "raw options and Impact invocation options reach their real execution paths", %{
    tmp_dir: root
  } do
    raw_marker = Path.join(root, "raw-ran")

    raw = %{
      mode: :raw,
      opts: @runner,
      stages: [
        %{
          commands: [
            [id: "raw", command: "sh", args: ["-c", "printf raw > \"$1\"", "sh", raw_marker]]
          ]
        }
      ]
    }

    assert run_driver(root, raw) =~ "WORKLOAD_RESULT"
    assert File.read!(raw_marker) == "raw"

    config = fixture!(root, ["ok"]) |> Map.put(:mode, :impact)
    config = %{config | opts: [runner: @runner]}
    run_driver(root, config)
    assert File.read!(marker(root, "ok")) == "run\n"
    run_driver(root, config)
    assert File.read!(marker(root, "ok")) == "run\n"
    run_driver(root, %{config | opts: Keyword.put(config.opts, :force, true)})
    assert File.read!(marker(root, "ok")) == "run\nrun\n"
  end

  @tag :private_dir
  test "script entry point accepts a fixture without changing the test VM argv", %{tmp_dir: root} do
    marker = Path.join(root, "entry-ran")
    fixture = Path.join(root, "entry.exs")

    config = %{
      mode: :raw,
      opts: @runner,
      stages: [
        %{
          commands: [
            [id: "entry", command: "sh", args: ["-c", "printf ok > \"$1\"", "sh", marker]]
          ]
        }
      ]
    }

    File.write!(fixture, inspect(config, limit: :infinity, printable_limit: :infinity))
    original = System.argv()
    {output, 0} = IsolatedVM.command(IsolatedVM.executable(), IsolatedVM.args([@driver, fixture]))
    assert output =~ "WORKLOAD_US="
    assert File.read!(marker) == "ok"
    assert System.argv() == original
  end

  defp run_driver(root, config) do
    path = Path.join(root, "fixture.exs")
    File.write!(path, inspect(config, limit: :infinity, printable_limit: :infinity))
    capture_io(fn -> Workload.run_file!(path) end)
  end

  # A tiny observable executable fixture, not a production Mix substitute.
  # The real workspace planner and runner still choose and execute each command.
  defp fixture!(root, projects) do
    File.mkdir_p!(Path.join(root, "bin"))
    mix = Path.join(root, "bin/mix")

    File.write!(mix, ~S"""
    #!/bin/sh
    printf 'run\n' >> .blitz/ran
    printf 'workload-output\n'
    case "$PWD" in */fail) exit 7;; esac
    """)

    File.chmod!(mix, 0o755)

    for project <- projects do
      path = Path.join(root, project)
      File.mkdir_p!(Path.join(path, ".blitz"))

      File.write!(Path.join(path, "mix.exs"), """
      defmodule WorkloadFixture.MixProject do
        use Mix.Project
        def project, do: [app: :workload_fixture, version: "0.1.0", deps: []]
      end
      """)
    end

    workspace = [
      root: root,
      projects: projects,
      tasks: [
        compile: [
          args: ["compile"],
          preflight?: false,
          resources: [cpu: 1, memory_mib: 2],
          env: {__MODULE__, :path_env}
        ]
      ]
    ]

    %{mode: :workspace, workspace: workspace, task: :compile, opts: []}
  end

  @doc false
  def path_env(%{root: root}) do
    [{"PATH", Path.join(root, "bin") <> ":" <> (System.get_env("PATH") || "")}]
  end

  defp marker(root, project), do: Path.join([root, project, ".blitz", "ran"])
end
