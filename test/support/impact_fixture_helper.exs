defmodule Blitz.TestSupport.ImpactFixture do
  @moduledoc false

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

  def git!(root, args), do: Blitz.TestSupport.Fixture.git!(root, args)
end
