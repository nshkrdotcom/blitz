
alias Blitz.MixWorkspace
alias Blitz.MixWorkspace.Impact

measure = fn name, fun ->
  IO.puts("BENCH_BEGIN #{name}")
  start = System.monotonic_time(:microsecond)
  result = fun.()
  IO.puts("BENCH_TIME #{name} #{System.monotonic_time(:microsecond) - start}")
  result
end

mode = System.fetch_env!("BLITZ_BENCH_MODE")

if mode in ["raw_default", "raw_budget"] do
  commands =
    for n <- 1..100 do
      Blitz.command(
        id: Integer.to_string(n),
        command: "/usr/bin/printf",
        args: ["%s\n", Integer.to_string(n)]
      )
    end

  opts =
    if mode == "raw_default" do
      []
    else
      [announce?: false, emit_output?: false,
       budget: [cpu: 2, memory_mib: 2048]]
    end

  [results] = measure.("raw", fn ->
    Blitz.run!([%{commands: commands}], opts)
  end)

  100 = length(results)

  Enum.with_index(results, 1)
  |> Enum.each(fn {result, n} ->
    unless result.exit_code == 0 and
             result.output_tail == [Integer.to_string(n)],
      do: raise("Incorrect raw result")
  end)

  IO.puts("BENCH_PROOF raw 100")
else
  root = System.fetch_env!("BLITZ_FIXTURE")
  projects = if mode == "acquisition", do: ["a"], else: ["a", "b", "c"]

  workspace = [
    root: root,
    projects: projects,
    tasks: [
      compile: [args: ["compile", "--force"], mix_env: :dev],
      deps_get: [args: ["deps.get"], mix_env: :dev]
    ]
  ]

  verify_builds = fn ->
    for project <- projects do
      files = Path.wildcard(Path.join([root, project, "_build", "**", "*.beam"]))
      if files == [], do: raise("Missing compiled project: #{project}")
    end
  end

  case mode do
    "ordinary_default" ->
      :ok = measure.("workspace", fn ->
        MixWorkspace.run!(workspace, :compile, [])
      end)
      verify_builds.()
      IO.puts("BENCH_PROOF workspace 3")

    "ordinary_budget" ->
      results = measure.("workspace", fn ->
        workspace
        |> MixWorkspace.plan(:compile, [])
        |> Blitz.run!(
          announce?: false,
          emit_output?: false,
          fail_fast?: true,
          budget: [cpu: 2, memory_mib: 2048]
        )
      end)

      verify_builds.()

      unless length(List.flatten(results)) == 3,
        do: raise("Incorrect command count")

      IO.puts("BENCH_PROOF workspace 3")

    "acquisition" ->
      :ok = measure.("acquisition", fn ->
        MixWorkspace.run!(workspace, :compile, [])
      end)

      verify_builds.()

      checkout = Path.join([root, "a", "deps", "fixture_dep"])
      {revision, 0} = System.cmd("git", ["-C", checkout, "rev-parse", "HEAD"])

      unless String.trim(revision) == System.fetch_env!("BLITZ_FIXTURE_REV"),
        do: raise("Wrong acquired revision")

      IO.puts("BENCH_PROOF acquisition pinned")

    "impact" ->
      phase = fn name, opts ->
        [result] = measure.(name, fn ->
          Impact.run_many!(workspace, [{:compile, []}], opts)
        end)

        IO.puts("BENCH_PROOF #{name} #{result.selected}/#{result.skipped}")
      end

      phase.("cold", [])
      verify_builds.()

      snapshot = root <> "-snapshot"
      File.mkdir_p!(snapshot)

      for project <- projects do
        File.cp_r!(
          Path.join([root, project, "_build"]),
          Path.join(snapshot, project)
        )
      end

      phase.("warm", [])

      path = Path.join([root, "shared", "lib", "shared.ex"])
      original = File.read!(path)
      File.write!(path, String.replace(original, ":initial", ":changed"))

      phase.("dirty", [])
      phase.("forced", [force: true])

      File.write!(path, original)

      for project <- projects do
        build = Path.join([root, project, "_build"])
        File.rm_rf!(build)
        File.cp_r!(Path.join(snapshot, project), build)
      end

      phase.("aba", [])
      verify_builds.()
  end
end
