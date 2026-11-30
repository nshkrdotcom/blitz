Code.require_file("measurement.exs", __DIR__)

defmodule Blitz.Bench.Representative do
  alias Blitz.MixWorkspace
  alias Blitz.MixWorkspace.Impact
  alias Blitz.Bench.Measurement
  alias Blitz.TestState.Store

  @dev_tasks [:format, :compile, :test, :credo]
  @scenarios ~w(force cold warm leaf transitive config missing-checkout)

  def run([phase, fixture, result, count, scenario, mode, pipeline]) do
    run([phase, fixture, result, count, scenario, mode, pipeline, "all"])
  end

  def run([phase, fixture, result, count, scenario, mode, pipeline, max_cpu_arg]) do
    run([phase, fixture, result, count, scenario, mode, pipeline, max_cpu_arg, nil, nil, nil])
  end

  def run([
        phase,
        fixture,
        result,
        count,
        scenario,
        mode,
        pipeline,
        cpu,
        arm,
        pair,
        id,
        "--reuse-inspector"
      ]) do
    run([phase, fixture, result, count, scenario, mode, pipeline, cpu, arm, pair, id], true)
  end

  def run(args), do: run(args, false)

  defp run(
         [
           phase,
           fixture,
           result,
           count,
           scenario,
           mode,
           pipeline,
           max_cpu_arg,
           arm,
           pair,
           fixture_id
         ],
         reuse_inspector?
       ) do
    count = String.to_integer(count)

    max_cpu =
      case max_cpu_arg do
        "all" ->
          nil

        raw ->
          case Integer.parse(raw) do
            {n, ""} when n > 0 -> n
            _ -> raise("invalid max_cpu parameter: #{inspect(raw)}")
          end
      end

    unless count in 10..30 and scenario in @scenarios and mode in ~w(default elastic trace pss) and
             pipeline in ~w(dev heavy),
           do: raise("invalid representative benchmark parameters")

    root = Path.join(fixture, "workspace")
    projects = for i <- 0..(count - 1), do: "apps/" <> name(i)
    config = [root: root, projects: projects, tasks: tasks()]

    case phase do
      "setup" ->
        setup(fixture, root, projects, config, count)

      "sample" ->
        tasks = if pipeline == "heavy", do: @dev_tasks ++ [:dialyzer, :docs], else: @dev_tasks

        identity = %{
          arm: arm,
          pair: pair && String.to_integer(pair),
          pipeline: pipeline,
          fixture_id: fixture_id,
          requested_cpu: max_cpu,
          reuse_inspector: reuse_inspector?
        }

        if arm do
          unless arm in ~w(candidate retained released) and scenario == "cold" and
                   pipeline == "dev" and mode in ~w(default trace) and is_integer(max_cpu) and
                   identity.pair in 1..3 and
                   File.read!(Path.join(fixture, ".blitz-benchmark-fixture-id")) ==
                     fixture_id <> "\n",
                 do: raise("invalid focused sample identity or fixture")
        end

        sample(fixture, root, projects, config, count, scenario, mode, result, tasks, identity)

      _ ->
        raise("expected setup or sample")
    end
  end

  defp name(i), do: "p" <> String.pad_leading(Integer.to_string(i), 2, "0")
  defp mod(i), do: "Bench" <> String.upcase(name(i))
  # Explicit acyclic branches; 0 feeds a chain and fanout, 1 is independent,
  # 2 and 3 share the external sibling, last is a genuine independent leaf.
  defp deps(i, count) do
    cond do
      i == count - 1 or i in [0, 1] -> []
      i in [2, 3] -> [:external]
      i in [4, 5, 6] -> [0]
      i in [7, 8] -> [i - 3, 2]
      i in [9, 10] -> [1, 3]
      true -> [rem(i, 3) + 4]
    end
  end

  defp tasks do
    [
      compile: [args: ["compile", "--warnings-as-errors"], mix_env: "dev"],
      test: [args: ["test", "--seed", "0"], mix_env: "test"],
      format: [args: ["format", "--check-formatted"], mix_env: "dev"],
      credo: [args: ["credo", "--strict"], mix_env: "dev"],
      dialyzer: [args: ["dialyzer"], mix_env: "dev"],
      docs: [args: ["docs"], mix_env: "dev"],
      deps_get: [args: ["deps.get", "--check-locked"], preflight?: false]
    ]
  end

  defp setup(fixture, root, projects, config, count) do
    unless not File.exists?(fixture), do: raise("setup requires a new fixture directory")
    File.mkdir_p!(root)
    File.write!(Path.join(fixture, ".blitz-benchmark-owned"), "representative-v1\n")
    File.mkdir_p!(Path.join(fixture, "proof"))
    external = Path.join(fixture, "external/shared")

    write(
      external,
      "mix.exs",
      "defmodule BenchShared.MixProject do\n  use Mix.Project\n  def project, do: [app: :bench_shared, version: \"0.1.0\", elixir: \"~> 1.18\"]\nend\n"
    )

    write(
      external,
      "lib/shared.ex",
      "defmodule BenchShared do\n  @moduledoc \"Shared fixture dependency.\"\n  def value, do: 7\nend\n"
    )

    write(external, "mix.lock", "%{}\n")
    lock = File.read!(Path.expand("../mix.lock", __DIR__))

    write(
      root,
      "mix.exs",
      "defmodule BenchWorkspace.MixProject do\n  use Mix.Project\n  def project, do: [app: :bench_workspace, version: \"0.1.0\"]\nend\n"
    )

    write(root, ".gitignore", "_build/\ndeps/\ndoc/\npriv/plts/\n.blitz/\n")

    for {project, i} <- Enum.with_index(projects) do
      dir = Path.join(root, project)

      entries =
        Enum.map(deps(i, count), fn
          :external -> "{:bench_shared, path: \"../../../external/shared\"}"
          n -> "{:#{name(n)}, path: \"../#{name(n)}\"}"
        end)

      tools = [
        "{:credo, \"1.7.19\", only: [:dev, :test], runtime: false}",
        "{:dialyxir, \"1.4.9\", only: :dev, runtime: false}",
        "{:ex_doc, \"0.40.5\", only: :dev, runtime: false}"
      ]

      probe = receipt_source()

      write(
        dir,
        "mix.exs",
        probe <>
          """
          defmodule #{mod(i)}.MixProject do
            use Mix.Project
            def project do
              [app: :#{name(i)}, version: "0.1.0", elixir: "~> 1.18",
               deps: [#{Enum.join(entries ++ tools, ", ")}],
               docs: [main: "readme", extras: ["README.md"]],
               dialyzer: [plt_local_path: "priv/plts"]]
            end
          end
          """
      )

      write(dir, "mix.lock", lock)
      write(dir, ".formatter.exs", "[inputs: [\"mix.exs\", \"{lib,test}/**/*.{ex,exs}\"]]\n")
      write(dir, "README.md", "# #{mod(i)}\n\nDisposable benchmark project.\n")
      write(dir, "test/test_helper.exs", "ExUnit.start()\n")

      values =
        Enum.map(deps(i, count), fn
          :external -> "BenchShared.value()"
          n -> "#{mod(n)}.value()"
        end)

      expression = Enum.join([Integer.to_string(i + 1) | values], " + ")

      write(
        dir,
        "lib/#{name(i)}.ex",
        "defmodule #{mod(i)} do\n  @moduledoc \"Generated application #{i}.\"\n  def value, do: #{expression}\nend\n"
      )

      write(
        dir,
        "test/#{name(i)}_test.exs",
        "defmodule #{mod(i)}Test do\n  use ExUnit.Case, async: true\n  test \"recursive dependency value\" do\n    assert #{mod(i)}.value() == #{value(i, count)}\n  end\nend\n"
      )

      for j <- 1..(3 + rem(i * 7, 20)) do
        write(
          dir,
          "lib/worker_#{j}.ex",
          "defmodule #{mod(i)}.Worker#{j} do\n  @moduledoc \"Generated worker #{j}.\"\n  @spec checksum([integer()]) :: integer()\n  def checksum(values), do: Enum.reduce(values, #{j}, fn value, acc -> value * #{j + 1} + acc end)\nend\n"
        )
      end
    end

    projects
    |> Task.async_stream(&provision_project!(config, root, &1, lock),
      max_concurrency: min(4, System.schedulers_online()),
      timeout: :infinity,
      ordered: false
    )
    |> Enum.each(fn {:ok, :ok} -> :ok end)

    clear_proof(fixture)

    IO.puts(
      "Provisioned #{length(projects)} projects, pinned tooling and PLTs; no Blitz evidence primed"
    )
  end

  defp provision_project!(config, root, project, lock) do
    IO.puts("Fixture project #{project}: fetching locked dependencies")
    command!(config, project, :compile, ["deps.get", "--check-locked"], false)
    command!(config, project, :test, ["deps.get", "--check-locked"], false)
    IO.puts("Fixture project #{project}: compiling dependencies")
    command!(config, project, :compile, ["deps.compile"], false)
    command!(config, project, :test, ["deps.compile"], false)
    command!(config, project, :format, ["format"], false)
    IO.puts("Fixture project #{project}: preparing Dialyzer PLT")
    command!(config, project, :dialyzer, ["dialyzer", "--plt"], false)

    unless File.read!(Path.join([root, project, "mix.lock"])) == lock,
      do: raise("fixture lock changed: #{project}")

    IO.puts("Fixture project #{project}: ready")
    :ok
  end

  defp value(i, count),
    do:
      i + 1 +
        Enum.sum(
          Enum.map(deps(i, count), fn
            :external -> 7
            n -> value(n, count)
          end)
        )

  defp receipt_source do
    ~S"""
    argv = System.argv()
    if File.cwd!() == __DIR__ and System.get_env("MIX_DEPS_PATH") == Path.join(__DIR__, "deps") and
       List.first(argv) in ~w(compile test format credo dialyzer docs deps.get) do
      proof = Path.expand("../../../proof", __DIR__)
      if File.dir?(proof) do
        env = Map.new(~w(MIX_ENV MIX_TARGET MIX_BUILD_PATH MIX_DEPS_PATH HEX_OFFLINE), &{&1, System.get_env(&1)})
        receipt = %{project: "apps/" <> Path.basename(__DIR__), argv: argv, cwd: File.cwd!(), env: env,
          mix: System.find_executable("mix"), elixir: System.version(), otp: System.otp_release(),
          schedulers: :erlang.system_info(:schedulers), online: System.schedulers_online()}
        File.write!(Path.join(proof, "#{Path.basename(__DIR__)}-#{hd(argv)}-#{System.pid()}.json"), JSON.encode!(receipt))
      end
    end
    """
  end

  defp sample(fixture, root, projects, config, count, scenario, mode, output, tasks, identity) do
    max_cpu = identity.requested_cpu

    unless File.read!(Path.join(fixture, ".blitz-benchmark-owned")) == "representative-v1\n",
      do: raise("not a generated representative fixture")

    System.put_env("HEX_OFFLINE", "1")

    runner_opts =
      [announce?: false, emit_output?: false]
      |> then(fn opts ->
        if is_integer(max_cpu), do: Keyword.put(opts, :budget, cpu: max_cpu), else: opts
      end)

    if scenario not in ["cold", "force"],
      do: Impact.run_many!(config, tasks, runner_opts: runner_opts)

    clear_proof(fixture)
    leaf = List.last(projects)

    affected =
      case scenario do
        "leaf" ->
          edit(root, leaf, "lib/#{name(count - 1)}.ex")
          [leaf]

        "transitive" ->
          edit(root, hd(projects), "lib/#{name(0)}.ex")
          for {project, i} <- Enum.with_index(projects), reaches?(i, 0, count), do: project

        "config" ->
          edit(root, leaf, "mix.exs")
          [leaf]

        "missing-checkout" ->
          File.rm_rf!(Path.join([root, leaf, "deps/credo"]))
          [leaf]

        "warm" ->
          []

        _ ->
          projects
      end

    expected =
      for project <- affected,
          task <- tasks,
          do: [project, to_string(task)]

    # A recovered missing checkout revokes that project's old task coverage.
    expected =
      if scenario == "missing-checkout", do: [[leaf, "deps.get"] | expected], else: expected

    input = inputs(root, projects, fixture)
    opts = [force: scenario == "force", runner_opts: runner_opts]

    opts =
      if mode == "elastic",
        do: Keyword.update!(opts, :runner_opts, &Keyword.put(&1, :elastic_cpu?, true)),
        else: opts

    events = Path.join(Path.dirname(output), Path.basename(output) <> ".events.ndjson")

    owner = self()

    # Keep diagnostic file writes and JSON encoding out of the measured interval.
    # Timing samples collect just the scheduler's actual startup budget.
    sink = fn event, fields ->
      if mode == "trace" or event == :run_started do
        send(owner, {:blitz_bench_event, event, System.monotonic_time(:microsecond), fields})
      end
    end

    Measurement.start()
    before = System.monotonic_time(:microsecond)

    {summaries, error} =
      try do
        result =
          if mode == "trace" or identity.arm in ["candidate", "retained"] do
            internal = [event_sink: sink]

            internal =
              if identity.arm in ["candidate", "retained"],
                do: Keyword.put(internal, :provider, observed_provider(owner)),
                else: internal

            internal =
              if mode == "trace" and identity.arm != "retained",
                do: Keyword.put(internal, :profile?, true),
                else: internal

            internal =
              if identity.reuse_inspector,
                do: Keyword.put(internal, :reuse_inspector?, true),
                else: internal

            apply(Impact, :run_many_internal!, [config, tasks, opts, internal])
          else
            Impact.run_many!(config, tasks, opts)
          end

        {result, nil}
      rescue
        error -> {[], Exception.format(:error, error, __STACKTRACE__)}
      end

    elapsed = System.monotonic_time(:microsecond) - before
    Measurement.stop()

    {observed, released_budgets, detections} = collect_events([], [], [])

    started_budgets =
      for %{event: :run_started, fields: fields} <- observed do
        Map.take(fields, [:explicit_cpu_mcpu, :nominal_mcpu])
      end

    budgets = released_budgets ++ started_budgets

    budget_ok =
      is_nil(identity.arm) or
        case budgets do
          [%{explicit_cpu_mcpu: explicit, nominal_mcpu: nominal}] ->
            explicit == max_cpu * 1000 and is_integer(nominal) and nominal > 0 and
              nominal <= explicit

          _ ->
            false
        end

    budget_ok =
      budget_ok and (identity.arm not in ["candidate", "retained"] or detections == budgets)

    if mode == "trace" do
      rows =
        observed
        |> Enum.sort_by(& &1.at)
        |> Enum.map(fn event ->
          JSON.encode!(%{event | at: event.at - before, fields: trace_fields(event.fields)}) <>
            "\n"
        end)

      File.write!(events, rows)
    end

    receipts =
      Path.wildcard(Path.join(fixture, "proof/*.json"))
      |> Enum.map(&(File.read!(&1) |> JSON.decode!()))

    actual = Enum.sort(Enum.map(receipts, &[&1["project"], hd(&1["argv"])]))
    executed = Enum.flat_map(summaries, &Map.get(&1, :executed_results, []))
    selected = Enum.sum(Enum.map(summaries, & &1.selected))
    skipped = Enum.sum(Enum.map(summaries, & &1.skipped))

    result_keys =
      Enum.sort(Enum.map(executed, &[&1.project_path, task_name(&1.task)]))

    output_ok =
      :docs not in tasks or
        Enum.all?(projects, &File.regular?(Path.join([root, &1, "doc/index.html"])))

    materialized = File.dir?(Path.join([root, leaf, "deps/credo"]))
    expected = Enum.sort(expected)

    expected_commands =
      for project <- projects, task <- tasks do
        [
          project,
          to_string(task),
          MixWorkspace.task_args(config, task),
          Path.join(root, project),
          Map.new(MixWorkspace.command_env(config, project, task))
        ]
      end

    receipts_ok =
      Enum.all?(receipts, fn r ->
        if hd(r["argv"]) == "deps.get",
          do: r["project"] == leaf and r["cwd"] == Path.join(root, leaf),
          else:
            Enum.any?(expected_commands, fn [p, t, a, cwd, env] ->
              p == r["project"] and t == hd(r["argv"]) and a == r["argv"] and cwd == r["cwd"] and
                Enum.all?(r["env"], fn {k, v} -> v == Map.get(env, k, System.get_env(k)) end)
            end)
      end)

    stable = inputs(root, projects, fixture) == input
    evidence = if is_nil(error), do: current_evidence(config, tasks), else: nil

    results_ok =
      (result_keys == expected and Enum.all?(executed, &(&1.exit_code == 0))) or
        (is_nil(identity.arm) and is_nil(evidence) and executed == [])

    proof = %{
      expected: expected,
      cpu_budget_ok: budget_ok,
      actual: actual,
      receipts_ok: receipts_ok,
      results_ok: results_ok,
      stable_inputs: stable,
      evidence: evidence,
      outputs: output_ok,
      materialized: materialized,
      selected: selected,
      skipped: skipped
    }

    valid =
      is_nil(error) and budget_ok and expected == actual and selected == length(expected) and
        skipped ==
          length(projects) * length(tasks) - Enum.count(expected, &(List.last(&1) != "deps.get")) and
        output_ok and materialized and receipts_ok and stable and results_ok and evidence != false

    report = %{
      schema: "blitz-representative-v1",
      scenario: scenario,
      mode: mode,
      sample: identity,
      cpu_budgets: budgets,
      cpu_detections: detections,
      projects: projects,
      count: count,
      graph:
        for(i <- 0..(count - 1), into: %{}, do: {name(i), Enum.map(deps(i, count), &to_string/1)}),
      elapsed_ms: elapsed / 1000,
      inputs: input,
      proof: proof,
      receipts: receipts,
      summaries: Enum.map(summaries, &Map.take(&1, [:selected, :skipped, :total])),
      actual_results:
        Enum.map(
          executed,
          &Map.take(&1, [
            :project_path,
            :task,
            :exit_code,
            :status,
            :reusable,
            :duration_ms,
            :queue_wait_ms
          ])
        ),
      work_equivalent: valid,
      error: error
    }

    File.write!(output, JSON.encode!(report) <> "\n")
    unless valid, do: raise("representative work proof failed; inspect #{output}")
  end

  # Use the real provider, recording every discovery including a scope change.
  # The historical v2 and current v3 runners accept this same internal provider.
  defp observed_provider(owner) do
    %{
      detect: fn ceilings ->
        budget = apply(Blitz.Resources, :detect, [ceilings])

        send(
          owner,
          {:blitz_bench_detection,
           %{
             explicit_cpu_mcpu: budget.explicit_cpu_millicpus,
             nominal_mcpu: budget.cpu_millicpus
           }}
        )

        budget
      end,
      sample: fn budget, opts -> apply(Blitz.Resources, :sample, [budget, opts]) end,
      elastic_sample: fn budget -> apply(Blitz.Resources, :elastic_sample, [budget]) end
    }
  end

  defp collect_events(events, budgets, detections) do
    receive do
      {:blitz_bench_event, event, at, fields} ->
        collect_events([%{event: event, at: at, fields: fields} | events], budgets, detections)

      {:blitz_bench_cpu, fields} ->
        collect_events(events, [fields | budgets], detections)

      {:blitz_bench_detection, fields} ->
        collect_events(events, budgets, [fields | detections])
    after
      0 -> {Enum.reverse(events), Enum.reverse(budgets), Enum.reverse(detections)}
    end
  end

  defp task_name(task) when task in [:deps_get, "deps_get"], do: "deps.get"
  defp task_name(task), do: to_string(task)

  defp current_evidence(config, tasks) do
    store = Store.new(config[:root])

    if Path.basename(store.root) == "test_state_v3" do
      Enum.all?(tasks, fn task ->
        plan = Impact.plan(config, task, [], [])
        decisions = Enum.flat_map(plan.stages, & &1.decisions)

        length(decisions) == length(config[:projects]) and
          Enum.all?(decisions, fn decision ->
            identity = apply(Impact, :expected_identity, [decision])

            decision.decision == :skip and
              match?(
                {:ok, %{status: "passed", reusable: true}},
                apply(Store, :lookup, [plan.store, identity])
              )
          end)
      end)
    end
  end

  defp trace_fields(fields), do: fields |> Map.delete(:scheduler) |> trace_term()

  defp trace_term(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {key, trace_term(item)} end)

  defp trace_term(value) when is_list(value), do: Enum.map(value, &trace_term/1)
  defp trace_term(value) when is_binary(value) or is_number(value) or is_atom(value), do: value
  defp trace_term(value), do: inspect(value)

  defp reaches?(i, n, count),
    do:
      i == n or
        Enum.any?(deps(i, count), fn
          :external -> false
          d -> reaches?(d, n, count)
        end)

  defp edit(root, project, file),
    do: File.write!(Path.join([root, project, file]), "\n# Benchmark input edit.\n", [:append])

  defp inputs(root, projects, fixture) do
    roots =
      [root | Enum.map(projects, &Path.join(root, &1))] ++ [Path.join(fixture, "external/shared")]

    patterns = [
      "mix.exs",
      "mix.lock",
      ".formatter.exs",
      "README.md",
      "lib/**/*.ex",
      "test/**/*.exs"
    ]

    for dir <- roots,
        pattern <- patterns,
        file <- Path.wildcard(Path.join(dir, pattern)),
        into: %{} do
      {Path.relative_to(file, fixture),
       Base.encode16(:crypto.hash(:sha256, File.read!(file)), case: :lower)}
    end
  end

  defp clear_proof(fixture) do
    for file <- Path.wildcard(Path.join(fixture, "proof/*.json")), do: File.rm!(file)
  end

  defp write(root, relative, content) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp command!(config, project, task, args, offline?) do
    env =
      Map.new(MixWorkspace.command_env(config, project, task))
      |> Map.put("HEX_OFFLINE", if(offline?, do: "1", else: nil))
      |> Map.to_list()

    {output, status} =
      System.cmd("mix", args,
        cd: Path.join(config[:root], project),
        env: env,
        stderr_to_stdout: true
      )

    IO.binwrite(output)

    unless status == 0,
      do: raise("fixture provisioning failed: #{project} #{inspect(args)} (#{status})")
  end
end

Blitz.Bench.Representative.run(Enum.drop_while(System.argv(), &(&1 == "--")))
