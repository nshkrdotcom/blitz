# Candidate-only diagnostic: ten actual Mix projects, shared path dependency,
# and five task contexts. Not a wall-time A/B qualification.
[root] = System.argv() |> Enum.reject(&(&1 == "--"))
false = File.exists?(root)
File.mkdir_p!(root)

try do
  projects = Enum.map(0..9, &"project#{&1}")

  for {project, n} <- Enum.with_index(projects) do
    dir = Path.join(root, project)
    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(Path.join(dir, "test"))
    deps = if n == 0, do: "[]", else: "[{:project0, path: \"../project0\"}]"
    module = "Scale#{n}"

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule #{module}.MixProject do
      use Mix.Project
      def project, do: [app: :#{project}, version: "0.1.0", deps: #{deps}]
    end
    """)

    File.write!(Path.join(dir, "lib/value.ex"), """
    defmodule #{module} do
      def value, do: #{if n == 0, do: "42", else: "Scale0.value()"}
    end
    """)

    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(dir, "test/value_test.exs"), """
    defmodule #{module}Test do
      use ExUnit.Case
      test "shared dependency", do: assert(#{module}.value() == 42)
    end
    """)
  end

  tasks = [
    compile: [args: ["compile", "--warnings-as-errors"], mix_env: "dev"],
    test: [args: ["test", "--seed", "0"], mix_env: "test"],
    compile_prod: [args: ["compile", "--warnings-as-errors"], mix_env: "prod"],
    compile_test: [args: ["compile", "--warnings-as-errors"], mix_env: "test"],
    test_again: [args: ["test", "--seed", "1"], mix_env: "test"],
    deps_get: [args: ["deps.get"], preflight?: false]
  ]

  config = [root: root, projects: projects, tasks: tasks]
  specs = [:compile, :test, :compile_prod, :compile_test, :test_again]

  sink = fn
    :impact_metrics, fields -> IO.puts(JSON.encode!(fields))
    _name, _fields -> :ok
  end

  opts = [runner_opts: [announce?: false, emit_output?: false]]
  cold = Blitz.MixWorkspace.Impact.run_many_internal!(config, specs, opts, event_sink: sink)
  true = Enum.all?(cold, &(&1.selected == 10 and &1.skipped == 0))
  warm = Blitz.MixWorkspace.Impact.run_many_internal!(config, specs, opts, event_sink: sink)
  IO.inspect(Enum.map(warm, &Map.take(&1, [:selected, :skipped, :total])), label: "warm")
  true = Enum.all?(warm, &(&1.selected == 0 and &1.skipped == 10))
after
  File.rm_rf!(root)
end
