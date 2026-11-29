defmodule Blitz.Bench do
  alias Blitz.Bench.WorkProof
  alias Blitz.Examples.Fixture
  alias Blitz.MixWorkspace.Impact

  @modes ~w(baseline nominal elastic fixed strict-memory sequential)
  @scenarios ~w(cpu io heterogeneous memory workspace-cold workspace-warm workspace-dirty workspace-docs workspace-force workspace-missing-deps matrix)
  @switches [
    mode: :string,
    scenario: :string,
    repeats: :integer,
    seed: :integer,
    output: :string,
    baseline: :string,
    fixture_dir: :string,
    cpu: :integer,
    memory_mib: :integer,
    jobs: :integer,
    iterations: :integer,
    delay_ms: :integer,
    allocation_mib: :integer,
    diagnostics: :string,
    estimates: :string,
    telemetry: :boolean,
    baseline_child: :boolean,
    pair: :integer
  ]

  def run(args) do
    Code.ensure_loaded!(Blitz.Runner)
    opts = options!(args)

    cond do
      opts.mode == "baseline" and modern?() ->
        require!(
          not opts.baseline_child,
          "baseline checkout must load Blitz 0.5.0, not the current runner"
        )

        baseline!(opts, args)

      opts.scenario == "matrix" ->
        require!(modern?(), "the synthetic policy matrix must run in the current checkout")
        apply(Blitz.Bench.PolicyMatrix, :run, [opts.output])

      true ->
        physical!(opts)
    end
  end

  defp options!(args) do
    args = if List.first(args) == "--", do: tl(args), else: args
    {parsed, positional, invalid} = OptionParser.parse(args, strict: @switches)

    if positional != [] or invalid != [],
      do: raise("invalid benchmark arguments: #{inspect({positional, invalid})}")

    source = Path.expand("..", __DIR__)

    defaults = [
      mode: "nominal",
      scenario: "cpu",
      repeats: 3,
      seed: 20_261_128,
      output: Path.join(source, ".blitz/bench/results.ndjson"),
      baseline: nil,
      fixture_dir: Path.join(System.tmp_dir!(), "blitz-bench-#{:erlang.phash2(source)}"),
      cpu: nil,
      memory_mib: nil,
      jobs: 8,
      iterations: 400_000,
      delay_ms: 500,
      allocation_mib: 16,
      diagnostics: "off",
      estimates: "controlled",
      telemetry: false,
      baseline_child: false,
      pair: nil
    ]

    opts = Map.new(Keyword.merge(defaults, parsed))
    require!(opts.mode in @modes, "--mode must be one of #{Enum.join(@modes, ", ")}")

    require!(
      opts.scenario in @scenarios,
      "--scenario must be one of #{Enum.join(@scenarios, ", ")}"
    )

    require!(opts.diagnostics in ~w(off summary trace), "invalid diagnostics mode")

    require!(
      opts.estimates in ~w(controlled defaults),
      "--estimates must be controlled or defaults"
    )

    Enum.each(
      [:repeats, :jobs, :iterations, :allocation_mib],
      &require!(opts[&1] > 0, "#{&1} must be positive")
    )

    Enum.each(
      [:cpu, :memory_mib],
      &require!(is_nil(opts[&1]) or opts[&1] > 0, "#{&1} must be positive")
    )

    require!(is_nil(opts.pair) or opts.pair in 1..3, "pair must be 1, 2, or 3")
    require!(opts.delay_ms >= 0, "delay_ms must be non-negative")
    require!(opts.allocation_mib <= 128, "memory fixture is limited to 128 MiB per child")
    require!(opts.mode != "fixed" or not is_nil(opts.cpu), "fixed mode requires --cpu")

    require!(
      opts.mode != "elastic" or is_nil(opts.cpu),
      "elastic mode requires automatic CPU capacity"
    )

    if opts.mode == "sequential" and String.starts_with?(opts.scenario, "workspace-") and
         opts.scenario not in ~w(workspace-cold workspace-force),
       do: raise("sequential Mix has no impact cache; choose workspace-cold or workspace-force")

    if opts.mode == "baseline" and String.starts_with?(opts.scenario, "workspace-") and
         (opts.cpu || opts.memory_mib),
       do:
         raise(
           "0.5.0 workspace APIs do not forward runner budgets; compare default workspace or raw budgets"
         )

    %{opts | output: Path.expand(opts.output), fixture_dir: Path.expand(opts.fixture_dir)}
  end

  defp baseline!(opts, args) do
    root = opts.baseline || raise "baseline mode requires --baseline /path/to/0.5.0-checkout"
    require!(File.regular?(Path.join(root, "mix.exs")), "baseline checkout has no mix.exs")
    script = Path.join(__DIR__, "run.exs")
    # Exactly the same harness and fixture path run inside the old checkout. The
    # child chooses only APIs/options supported by 0.5.0; it never loads new lib/.
    args = if List.first(args) == "--", do: tl(args), else: args

    args =
      args ++ ["--output", opts.output, "--fixture-dir", opts.fixture_dir, "--baseline-child"]

    {_stream, status} =
      System.cmd("mix", ["run", script, "--" | args],
        cd: root,
        stderr_to_stdout: true,
        into: IO.stream(:stdio, :line)
      )

    require!(
      status == 0,
      "baseline benchmark failed with exit #{status}; inspect its NDJSON and logs"
    )
  end

  defp physical!(opts) do
    if opts.mode == "baseline",
      do: require!(version() == "0.5.0", "baseline checkout must load Blitz 0.5.0")

    run_id =
      to_string(System.system_time(:microsecond)) <>
        "-" <> to_string(System.unique_integer([:positive]))

    opts = Map.put(opts, :run_id, run_id)
    File.mkdir_p!(Path.dirname(opts.output))
    lock = opts.fixture_dir <> ".bench-lease"
    File.mkdir_p!(Path.dirname(lock))

    case File.mkdir(lock) do
      :ok ->
        :ok

      {:error, reason} ->
        raise "benchmark fixture is busy or unavailable: #{lock}: #{inspect(reason)}"
    end

    try do
      records = Enum.map(1..opts.repeats, &measure(opts, &1))
      summarize(records)

      require!(
        Enum.all?(records, & &1.work_equivalent),
        "benchmark correctness/work-equivalence gate failed"
      )
    after
      cleanup_fixture!(opts.fixture_dir)
      File.rmdir!(lock)
    end
  end

  defp measure(opts, repeat) do
    reset_fixture!(opts.fixture_dir)
    table = :ets.new(:blitz_bench_events, [:ordered_set, :public])

    sink = fn name, fields ->
      started = System.monotonic_time(:microsecond)
      key = System.unique_integer([:positive, :monotonic])
      :ets.insert(table, {key, started, name, Map.delete(fields, :scheduler)})

      :ets.update_counter(
        table,
        :sink_us,
        {2, System.monotonic_time(:microsecond) - started},
        {:sink_us, 0}
      )
    end

    log_base =
      Path.join(
        Path.dirname(opts.output),
        "logs/#{opts.mode}-#{opts.scenario}-#{opts.run_id}/#{repeat}"
      )

    File.mkdir_p!(log_base)
    prepared_at = System.monotonic_time(:microsecond)
    fixture = prepare!(opts, log_base)
    prepare_us = System.monotonic_time(:microsecond) - prepared_at
    budget = detect(opts)
    telemetry_before = telemetry(budget, opts.telemetry)

    File.write!(
      log_base <> "/fixture.json",
      encode_line(%{
        manifest: fixture.manifest,
        expected: fixture.expected,
        commands: fixture[:commands]
      })
    )

    before = System.monotonic_time(:microsecond)

    outcome =
      try do
        if fixture.kind == :raw,
          do: run_raw(fixture, opts, sink),
          else: run_workspace(fixture, opts, sink)
      rescue
        error ->
          records = Map.get(error, :results) || []

          %{
            records: records,
            selected: length(records),
            skipped: nil,
            failed: Enum.count(records, &failed?/1),
            error: Exception.format(:error, error, __STACKTRACE__)
          }
      end

    elapsed_us = outcome[:invocation_us] || System.monotonic_time(:microsecond) - before
    if fixture.kind == :workspace, do: File.cp_r!(fixture.proof, log_base <> "/receipts")
    validation = validate_work(fixture, outcome, opts)
    File.write!(log_base <> "/work-proof.json", encode_line(validation))
    telemetry_after = telemetry(budget, opts.telemetry)
    {events, sink_us} = events(table)
    :ets.delete(table)
    event_path = log_base <> "/events.ndjson"
    File.write!(event_path, Enum.map(events, &encode_line/1))
    File.write!(log_base <> "/outcome.json", encode_line(outcome))
    finish = latest_event(events, :run_finished)
    impact = latest_event(events, :impact_metrics)
    memory = events |> Enum.filter(&Map.has_key?(&1.fields, :baseline)) |> Enum.map(& &1.fields)

    record = %{
      schema: "blitz-benchmark-v1",
      measurement: "physical",
      measured_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      version: version(),
      commit: git("rev-parse", ["HEAD"]),
      checkout_dirty: dirty?(),
      mode: opts.mode,
      scenario: opts.scenario,
      repeat: repeat,
      pair: opts.pair,
      seed: opts.seed,
      run_id: opts.run_id,
      fixture: fixture.manifest,
      fixture_path: opts.fixture_dir,
      expected_work: fixture.expected,
      work_equivalent: validation.ok?,
      work_mismatch: validation.reasons,
      work_proof: validation[:proof],
      host: host(budget),
      options:
        Map.take(opts, [
          :cpu,
          :memory_mib,
          :jobs,
          :iterations,
          :delay_ms,
          :allocation_mib,
          :diagnostics,
          :estimates,
          :telemetry
        ]),
      cache_state: String.replace_prefix(opts.scenario, "workspace-", ""),
      elapsed_ms: elapsed_us / 1000,
      fixture_prepare_ms: prepare_us / 1000,
      attempted: outcome.selected,
      executed: length(outcome.records),
      skipped: outcome.skipped,
      skipped_unavailable_reason:
        if(is_nil(outcome.skipped), do: "orchestration raised before returning summaries"),
      failed: outcome.failed,
      actual_commands: Enum.map(outcome.records, &result_fields/1),
      maxima: %{
        active: measurement(max_active(events), "no admission events in this API/version"),
        reserved_mcpu: measurement(finish[:max_weight], "no runner reservation instrumentation"),
        reserved_mib: measurement(finish[:max_reserved], "no runner reservation instrumentation")
      },
      memory_policy: %{
        requested: if(opts.mode == "strict-memory", do: "strict", else: "dynamic"),
        observations: memory,
        waiting_ms: measurement(finish[:memory_wait_ms], "not instrumented"),
        fallback_reasons: finish[:reasons] || %{}
      },
      counters: counters(finish, impact),
      output_processing: output_costs(events, outcome, opts),
      cpu_pressure: %{before: telemetry_before, after: telemetry_after},
      peak_memory_mib:
        measurement(
          nil,
          "no dedicated resettable workload cgroup; shared lifetime peaks are not workload peaks"
        ),
      scope_memory_peaks: scope_peaks(budget),
      measurement_overhead: %{
        event_sink_us: sink_us,
        external_telemetry_probes: if(opts.telemetry, do: 2, else: 0),
        external_telemetry_us: telemetry_before.probe_us + telemetry_after.probe_us
      },
      raw_event_path: event_path,
      raw_outcome_path: log_base <> "/outcome.json",
      error: outcome[:error]
    }

    File.write!(opts.output, encode_line(record), [:append])

    IO.puts(
      "#{opts.mode} #{opts.scenario} repeat #{repeat}: #{Float.round(record.elapsed_ms, 2)} ms; " <>
        "executed=#{record.executed}, skipped=#{record.skipped}, equivalent=#{record.work_equivalent}"
    )

    record
  end

  defp prepare!(opts, log_base) do
    if String.starts_with?(opts.scenario, "workspace-") do
      prepare_workspace!(opts, log_base)
    else
      executable = System.find_executable("elixir") || raise "elixir executable is required"

      jobs =
        Enum.map(1..opts.jobs, fn n ->
          kind = job_kind(opts.scenario, n)

          iterations =
            opts.iterations * if(opts.scenario == "heterogeneous" and n == 1, do: 4, else: 1)

          id = "job-#{n}"
          marker = Path.join(opts.fixture_dir, id <> ".json")

          args = [
            Path.join(__DIR__, "job.exs"),
            "--kind",
            kind,
            "--marker",
            marker,
            "--id",
            id,
            "--seed",
            to_string(opts.seed + n),
            "--iterations",
            to_string(iterations),
            "--delay-ms",
            to_string(opts.delay_ms),
            "--allocation-mib",
            to_string(opts.allocation_mib)
          ]

          command =
            [
              id: id,
              command: executable,
              args: args,
              output_path: Path.join(log_base, id <> ".log")
            ]
            |> raw_resource_options(opts)
            |> Blitz.command()

          %{
            command: command,
            marker: marker,
            kind: kind,
            iterations: iterations,
            seed: opts.seed + n
          }
        end)

      manifest = %{
        jobs: Enum.map(jobs, &Map.take(&1, [:kind, :iterations, :seed])),
        script_sha256: digest(File.read!(Path.join(__DIR__, "job.exs"))),
        allocation_mib: opts.allocation_mib,
        delay_ms: opts.delay_ms,
        estimated_cpu: if(opts.estimates == "controlled", do: 1),
        estimated_memory_mib: if(opts.estimates == "controlled", do: 384 + opts.allocation_mib)
      }

      %{
        kind: :raw,
        stages: [%{commands: Enum.map(jobs, & &1.command)}],
        jobs: jobs,
        manifest: Map.put(manifest, :digest, digest(JSON.encode!(safe(manifest)))),
        expected: %{executed: opts.jobs, skipped: 0, receipt_ids: Enum.map(jobs, & &1.command.id)}
      }
    end
  end

  defp raw_resource_options(command, %{estimates: "controlled", allocation_mib: allocation}),
    do: Keyword.put(command, :resources, cpu: 1, memory_mib: 384 + allocation)

  defp raw_resource_options(command, _opts), do: command

  defp prepare_workspace!(opts, log_base) do
    remote? = opts.scenario == "workspace-missing-deps"
    # Both arms use the same inert root manifest. The old child still executes
    # only the library compiled in its own detached checkout.
    fixture =
      Fixture.create!(opts.fixture_dir, Path.expand("..", __DIR__),
        remote?: remote?,
        format?: false
      )

    proof = Path.join(opts.fixture_dir, ".blitz/bench-proof")
    File.rm_rf!(proof)
    File.mkdir_p!(proof)

    Enum.each(fixture.projects, fn project ->
      name = Path.basename(project)
      path = Path.join([opts.fixture_dir, project, "test", name <> "_test.exs"])
      receipt = Path.join(proof, name <> ".receipt")

      contents =
        File.read!(path)
        |> String.replace(
          "    assert",
          "    File.write!(#{inspect(receipt)}, \"tested\\n\", [:append])\n    assert"
        )

      File.write!(path, contents)
    end)

    config =
      if opts.estimates == "controlled" do
        Keyword.update!(fixture.config, :tasks, fn tasks ->
          Enum.map(tasks, fn {name, task} ->
            {name, Keyword.put(task, :resources, cpu: 2, memory_mib: 768)}
          end)
        end)
      else
        fixture.config
      end

    specs = [:compile, :test]
    qualified? = WorkProof.enabled?(opts)
    if qualified?, do: WorkProof.install!(opts.fixture_dir, fixture.projects)

    commands = if qualified?, do: WorkProof.commands(config, fixture.projects, specs), else: []
    inputs = if qualified?, do: WorkProof.inputs(opts.fixture_dir, fixture.projects)

    prime_fixture = %{
      kind: :workspace,
      config: config,
      specs: specs,
      projects: fixture.projects,
      proof: proof,
      remote?: remote?,
      qualified?: qualified?,
      commands: commands,
      inputs: inputs
    }

    all = for task <- ~w(compile test), project <- fixture.projects, do: [project, task]

    if qualified?,
      do:
        require!(
          WorkProof.cold?(opts.fixture_dir, fixture.projects),
          "fixture is not cold before prime"
        )

    prime_records =
      if opts.scenario != "workspace-cold" do
        summaries =
          run_impact(
            config,
            specs,
            %{
              opts
              | mode: if(opts.mode == "baseline", do: "baseline", else: "nominal"),
                diagnostics: "off"
            },
            fn _name, _fields -> :ok end,
            true
          )

        prime = workspace_outcome(summaries)

        if qualified? do
          prepared = Map.put(prime_fixture, :expected, expected_workspace(all, all))
          File.cp_r!(proof, Path.join(log_base, "prime-receipts"))
          validation = validate_work(prepared, prime, opts, false)

          File.write!(
            Path.join(log_base, "prime-proof.json"),
            encode_line(%{validation: validation, outcome: prime})
          )

          require!(validation.ok?, "benchmark prime failed: #{inspect(validation.reasons)}")
        end

        prime.records
      else
        []
      end

    if opts.scenario == "workspace-dirty",
      do:
        File.write!(
          Path.join(opts.fixture_dir, "apps/alpha/lib/alpha.ex"),
          "\n# Measured source edit.\n",
          [:append]
        )

    if opts.scenario == "workspace-docs",
      do:
        File.write!(
          Path.join(opts.fixture_dir, "apps/alpha/README.md"),
          "\nMeasured documentation edit.\n",
          [:append]
        )

    if remote?, do: File.rm_rf!(Path.join(opts.fixture_dir, "apps/alpha/deps/fixture_remote"))
    File.rm_rf!(proof)
    File.mkdir_p!(proof)

    executed =
      case opts.scenario do
        scenario when scenario in ~w(workspace-cold workspace-force) ->
          all

        "workspace-dirty" ->
          Enum.filter(all, &(hd(&1) == "apps/alpha"))

        "workspace-missing-deps" ->
          [["apps/alpha", "deps_get"] | Enum.filter(all, &(hd(&1) == "apps/alpha"))]

        _ ->
          []
      end

    inputs = if qualified?, do: WorkProof.inputs(opts.fixture_dir, fixture.projects)

    Map.merge(prime_fixture, %{
      inputs: inputs,
      prime_records: prime_records,
      manifest: %{
        projects: fixture.projects,
        tasks: specs,
        module_result: 42,
        path_dependency: ["alpha", "bravo"],
        remote_dependency: remote?,
        estimates: opts.estimates,
        fixture_schema: if(qualified?, do: 2, else: 1),
        inputs: inputs
      },
      expected: expected_workspace(all, executed)
    })
  end

  defp expected_workspace(all, executed) do
    tested =
      executed
      |> Enum.filter(&(List.last(&1) == "test"))
      |> Enum.map(&Path.basename(hd(&1)))
      |> Enum.sort()

    skipped = all -- executed

    %{
      executed: length(executed),
      skipped: length(skipped),
      execution_set: Enum.sort(executed),
      skip_set: Enum.sort(skipped),
      tested_projects: tested
    }
  end

  defp run_raw(fixture, opts, sink) do
    result =
      cond do
        opts.mode == "sequential" ->
          sequential(fixture.stages)

        opts.mode == "baseline" ->
          Blitz.run(fixture.stages, baseline_options(opts))

        true ->
          apply(Blitz.Runner, :run_with_adapter, [
            fixture.stages,
            runner_options(opts),
            nil,
            %{},
            internal(opts, sink)
          ])
      end

    case result do
      {:ok, groups} ->
        outcome(List.flatten(groups), 0)

      {:ok, groups, _outcomes} ->
        outcome(List.flatten(groups), 0)

      {:error, error, groups} ->
        Map.put(outcome(List.flatten(groups), 0), :error, Exception.message(error))

      {:error, error, groups, _outcomes} ->
        Map.put(outcome(List.flatten(groups), 0), :error, Exception.message(error))
    end
  end

  defp run_workspace(fixture, opts, sink) do
    if opts.mode == "sequential" do
      stages = Enum.flat_map(fixture.specs, &Blitz.MixWorkspace.plan(fixture.config, &1, []))
      {:ok, groups} = sequential(stages)
      outcome(List.flatten(groups), 0)
    else
      started = System.monotonic_time(:microsecond)

      summaries =
        run_impact(fixture.config, fixture.specs, opts, sink, opts.scenario == "workspace-force")

      invocation_us = System.monotonic_time(:microsecond) - started
      Map.put(workspace_outcome(summaries), :invocation_us, invocation_us)
    end
  end

  defp workspace_outcome(summaries) do
    records = Enum.flat_map(summaries, &Map.get(&1, :executed_results, []))

    %{
      records: records,
      summaries:
        Enum.map(summaries, &Map.take(&1, [:selected, :skipped, :total, :fast_skipped?])),
      selected: Enum.sum(Enum.map(summaries, & &1.selected)),
      skipped: Enum.sum(Enum.map(summaries, & &1.skipped)),
      failed: Enum.count(records, &failed?/1)
    }
  end

  defp run_impact(config, specs, %{mode: "baseline"}, _sink, force) do
    apply(Impact, :run_many!, [config, specs, [force: force]])
  end

  defp run_impact(
         config,
         specs,
         %{
           mode: "nominal",
           diagnostics: "off",
           estimates: "defaults",
           cpu: nil,
           memory_mib: nil,
           telemetry: false
         },
         _sink,
         force
       ) do
    apply(Impact, :run_many!, [config, specs, [force: force]])
  end

  defp run_impact(config, specs, opts, sink, force) do
    apply(Impact, :run_many_internal!, [
      config,
      specs,
      [force: force, runner_opts: runner_options(opts)],
      internal(opts, sink)
    ])
  end

  defp sequential(stages) do
    groups =
      Enum.map(stages, fn stage ->
        Enum.map(stage.commands, fn command ->
          before = System.monotonic_time(:millisecond)

          {output, status} =
            System.cmd(command.command, command.args,
              cd: command.cd || File.cwd!(),
              env: command.env,
              stderr_to_stdout: true
            )

          if command.output_path, do: File.write!(command.output_path, output)

          %{
            id: command.id,
            command: command.command,
            args: command.args,
            cd: command.cd,
            task: Map.get(stage, :task),
            project_path: command.id,
            exit_code: status,
            failure_kind: if(status != 0, do: :exit_status),
            duration_ms: System.monotonic_time(:millisecond) - before,
            queue_wait_ms: 0,
            output_tail: String.split(output, "\n") |> Enum.take(-50)
          }
        end)
      end)

    {:ok, groups}
  end

  defp outcome(records, skipped),
    do: %{
      records: records,
      selected: length(records),
      skipped: skipped,
      failed: Enum.count(records, &failed?/1)
    }

  defp validate_work(fixture, outcome, opts, exact? \\ true)

  defp validate_work(%{kind: :raw} = fixture, outcome, _opts, _exact?) do
    bad =
      Enum.flat_map(fixture.jobs, fn job ->
        with {:ok, bytes} <- File.read(job.marker),
             {:ok, receipt} <- JSON.decode(bytes),
             true <-
               receipt["id"] == job.command.id and receipt["seed"] == job.seed and
                 receipt["kind"] == job.kind and receipt["status"] == "completed",
             true <- is_binary(receipt["digest"]) and byte_size(receipt["digest"]) == 64,
             true <- valid_receipt?(receipt, job, fixture.manifest) do
          []
        else
          _ -> ["missing/incorrect completion receipt for #{job.command.id}"]
        end
      end)

    reasons = bad ++ count_mismatches(fixture.expected, outcome)
    %{ok?: reasons == [] and outcome.failed == 0, reasons: reasons}
  end

  defp validate_work(%{kind: :workspace} = fixture, outcome, opts, exact?) do
    executed =
      Enum.map(outcome.records, fn record ->
        [Map.get(record, :project_path, Map.get(record, :id)), to_string(Map.get(record, :task))]
      end)
      |> Enum.sort()

    tested =
      Path.wildcard(Path.join(fixture.proof, "*.receipt"))
      |> Enum.map(&Path.basename(&1, ".receipt"))
      |> Enum.sort()

    reasons = count_mismatches(fixture.expected, outcome)

    reasons =
      if executed == fixture.expected.execution_set,
        do: reasons,
        else: ["executed task set differs" | reasons]

    reasons =
      if tested == fixture.expected.tested_projects,
        do: reasons,
        else: ["actual ExUnit receipts differ" | reasons]

    receipts_once? =
      Enum.all?(
        Path.wildcard(Path.join(fixture.proof, "*.receipt")),
        &(File.read!(&1) == "tested\n")
      )

    reasons =
      if receipts_once?, do: reasons, else: ["tests were executed more than once" | reasons]

    materialized? =
      not fixture.remote? or
        File.dir?(Path.join(fixture.config[:root], "apps/alpha/deps/fixture_remote"))

    reasons =
      if materialized?,
        do: reasons,
        else: ["required dependency checkout is still missing" | reasons]

    proof =
      if fixture.qualified? do
        WorkProof.validate(fixture, outcome, opts.mode != "baseline", exact?)
      end

    reasons = reasons ++ if(proof, do: proof.reasons, else: [])
    %{ok?: reasons == [] and outcome.failed == 0, reasons: reasons, proof: proof}
  rescue
    error ->
      %{ok?: false, reasons: [Exception.format(:error, error, __STACKTRACE__)], proof: nil}
  end

  defp valid_receipt?(%{"kind" => "cpu", "iterations" => iterations}, job, _manifest),
    do: iterations == job.iterations

  defp valid_receipt?(
         %{"kind" => "io", "bytes_read" => read, "bytes_written" => written},
         _job,
         _manifest
       ),
       do: read == 1_048_576 and written == read

  defp valid_receipt?(%{"kind" => "memory", "allocated_bytes" => bytes}, _job, manifest),
    do: bytes == manifest.allocation_mib * 1_048_576

  defp valid_receipt?(_receipt, _job, _manifest), do: false

  defp count_mismatches(expected, actual) do
    []
    |> mismatch(length(actual.records) == expected.executed, "executed command count differs")
    |> mismatch(actual.skipped == expected.skipped, "skip count differs")
    |> mismatch(actual.failed == 0, "command failure")
    |> mismatch(is_nil(actual[:error]), "orchestration or runner failure")
  end

  defp mismatch(reasons, true, _reason), do: reasons
  defp mismatch(reasons, false, reason), do: reasons ++ [reason]

  defp failed?(record),
    do: not is_nil(Map.get(record, :failure_kind)) or Map.get(record, :exit_code) != 0

  defp job_kind("heterogeneous", n), do: if(rem(n, 3) == 0, do: "io", else: "cpu")
  defp job_kind(kind, _n), do: kind

  defp baseline_options(opts),
    do: [budget: budget_options(opts), announce?: false, emit_output?: false]

  defp runner_options(opts) do
    baseline_options(opts) ++
      [diagnostics: diagnostics(opts.diagnostics), elastic_cpu?: opts.mode == "elastic"]
  end

  defp diagnostics("off"), do: :off
  defp diagnostics("summary"), do: :summary
  defp diagnostics("trace"), do: :trace

  defp internal(opts, sink),
    do: [
      memory_policy: if(opts.mode == "strict-memory", do: :strict, else: :dynamic),
      event_sink: sink
    ]

  defp budget_options(opts),
    do:
      [cpu: opts.cpu, memory_mib: opts.memory_mib]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

  defp detect(opts), do: apply(Blitz.Resources, :detect, [budget_options(opts)])
  defp modern?, do: function_exported?(Blitz.Runner, :run_with_adapter, 5)
  defp version, do: Application.spec(:blitz, :vsn) |> to_string()

  defp host(budget) do
    %{
      platform: :os.type(),
      architecture: :erlang.system_info(:system_architecture) |> to_string(),
      elixir: System.version(),
      otp: System.otp_release(),
      erts: :erlang.system_info(:version) |> to_string(),
      comparison_scope: comparison_scope(budget),
      parent_schedulers: System.schedulers_online(),
      cpu: cpu_report(budget),
      memory: memory_report(budget)
    }
  end

  # The 0.5.0 child loads its own library. Read its native report there only;
  # never reconstruct the removed fields in the current implementation.
  defp cpu_report(budget) do
    if modern?() do
      budget
      |> Map.take([
        :cpu_millicpus,
        :detected_cpu_millicpus,
        :explicit_cpu_millicpus,
        :cpu_sources
      ])
      |> Map.put(:scope, budget.initial_sample.scope)
    else
      Map.take(budget, [:cpu])
    end
  end

  defp memory_report(budget) do
    if modern?() do
      budget
      |> Map.take([:physical_memory_mib, :usable_physical_memory_mib, :explicit_memory_mib])
      |> Map.put(
        :initial_sample,
        Map.take(budget.initial_sample, [:status, :headroom_mib, :required?])
      )
    else
      Map.take(budget, [:memory_mib])
    end
  end

  defp comparison_scope(budget) do
    affinity =
      case File.read("/proc/self/status") do
        {:ok, status} -> Blitz.Resources.affinity_ids(status)
        _other -> nil
      end

    limits =
      Enum.map(budget.groups, fn {kind, controllers, path} ->
        files =
          case kind do
            "cgroup2" -> ~w(cpu.max memory.max memory.high)
            "cgroup" -> ~w(cpu.cfs_quota_us cpu.cfs_period_us memory.limit_in_bytes)
          end

        values =
          Map.new(files, fn name ->
            value =
              case File.read(Path.join(path, name)) do
                {:ok, contents} -> String.trim(contents)
                _other -> nil
              end

            {name, value}
          end)

        {kind, controllers, path, values}
      end)

    %{affinity: affinity, limits: Enum.sort(limits)}
  end

  defp telemetry(_budget, false),
    do: %{value: nil, reason: "extra harness pressure probes disabled", probe_us: 0}

  defp telemetry(budget, true) do
    before = System.monotonic_time(:microsecond)
    value = if modern?(), do: apply(Blitz.Resources, :elastic_sample, [budget])

    %{
      value: value,
      reason: if(is_nil(value), do: "version has no scope-validated pressure sampler"),
      probe_us: System.monotonic_time(:microsecond) - before
    }
  end

  defp scope_peaks(budget) do
    Enum.flat_map(Map.get(budget, :groups, []), fn {kind, _controllers, path} ->
      name = if kind == "cgroup2", do: "memory.peak", else: "memory.max_usage_in_bytes"

      case File.read(Path.join(path, name)) do
        {:ok, bytes} ->
          case Integer.parse(String.trim(bytes)) do
            {value, ""} ->
              [
                %{
                  scope: path,
                  bytes: value,
                  attribution: "shared scope lifetime high-water; not workload peak"
                }
              ]

            _ ->
              []
          end

        _ ->
          []
      end
    end)
  end

  defp counters(finish, impact) do
    runner = [
      :memory_probes,
      :memory_probe_ms,
      :pressure_probes,
      :pressure_probe_ms,
      :preparation_ms,
      :verification_ms,
      :degraded,
      :recovered,
      :elastic
    ]

    inputs = [
      :file_opens,
      :file_bytes,
      :project_observations,
      :tree_visits,
      :git_subprocesses,
      :inspector_subprocesses,
      :inspector_requests,
      :inspector_cache_hits,
      :inspector_faults,
      :inspector_recycles,
      :inspector_process_ms,
      :inspector_request_ms,
      :planning_ms,
      :index_reads,
      :index_writes,
      :index_scans
    ]

    Map.merge(
      Map.new(runner, &{&1, measurement(finish[&1], "runner counter unavailable")}),
      Map.new(
        inputs,
        &{&1, measurement(impact[&1], "not an impact run or version lacks this counter")}
      )
    )
    |> Map.put(
      :prunes,
      measurement(
        nil,
        "Impact counters precede lease teardown; total wall time includes final prune"
      )
    )
  end

  defp output_costs(events, outcome, opts) do
    observations = Enum.filter(events, &(&1.name == :output_metrics))
    supported? = modern?() and opts.mode not in ["baseline", "sequential"]
    available? = observations != [] or (supported? and outcome.records == [])
    metrics = [:output_chunks, :output_bytes, :output_lines, :output_emit_us, :output_io_us]
    unavailable = "this execution path/version has no output instrumentation"
    complete = Enum.count(observations, &Map.get(&1.fields, :complete?, false))
    total = length(observations)

    values =
      Map.new(metrics, fn key ->
        value = if available?, do: Enum.sum(Enum.map(observations, &Map.fetch!(&1.fields, key)))
        {key, measurement(value, unavailable)}
      end)

    Map.merge(values, %{
      observations: measurement(if(available?, do: total), unavailable),
      complete?: available? and complete == total and total == length(outcome.records),
      complete_observations: measurement(if(available?, do: complete), unavailable),
      partial_observations: measurement(if(available?, do: total - complete), unavailable),
      timing_scope:
        "completed emit/flush processing and completed raw-log/display IO calls; in-flight crash work is not estimated"
    })
  end

  defp events(table) do
    entries = :ets.tab2list(table)

    events =
      for {key, observed_us, name, fields} <- entries,
          is_integer(key),
          do: %{sequence: key, observed_us: observed_us, name: name, fields: fields}

    sink_us =
      case :ets.lookup(table, :sink_us) do
        [{:sink_us, value}] -> value
        [] -> 0
      end

    {Enum.sort_by(events, & &1.sequence), sink_us}
  end

  defp latest_event(events, name),
    do:
      events
      |> Enum.filter(&(&1.name == name))
      |> List.last(%{fields: %{}})
      |> Map.fetch!(:fields)

  defp max_active([]), do: nil

  defp max_active(events) do
    {_active, maximum} =
      Enum.reduce(events, {MapSet.new(), 0}, fn
        %{name: :admitted, fields: %{kind: :command, item: item}}, {active, maximum} ->
          active = MapSet.put(active, item)
          {active, max(maximum, MapSet.size(active))}

        %{name: :completed, fields: %{item: item}}, {active, maximum} ->
          {MapSet.delete(active, item), maximum}

        _event, acc ->
          acc
      end)

    maximum
  end

  defp result_fields(result) do
    Map.take(result, [
      :id,
      :project_path,
      :task,
      :stage,
      :command,
      :args,
      :cwd,
      :status,
      :env_hash,
      :command_hash,
      :task_state_hash,
      :result_id,
      :schema,
      :exit_code,
      :failure_kind,
      :failure_reason,
      :admission_reason,
      :duration_ms,
      :queue_wait_ms,
      :reusable,
      :reuse_reason
    ])
  end

  defp reset_fixture!(path) do
    cleanup_fixture!(path)
    File.mkdir_p!(path)
    File.write!(Path.join(path, ".blitz-benchmark-fixture"), "owned by Blitz benchmark v1\n")
  end

  defp cleanup_fixture!(path) do
    if File.exists?(path) do
      marker = Path.join(path, ".blitz-benchmark-fixture")

      require!(
        File.read(marker) == {:ok, "owned by Blitz benchmark v1\n"},
        "refusing to replace unmarked fixture directory #{path}"
      )

      File.rm_rf!(path)
    end
  end

  defp summarize(records) do
    values = records |> Enum.map(& &1.elapsed_ms) |> Enum.sort()
    middle = div(length(values), 2)

    median =
      if rem(length(values), 2) == 1,
        do: Enum.at(values, middle),
        else: (Enum.at(values, middle - 1) + Enum.at(values, middle)) / 2

    IO.puts(
      "#{length(records)} measured runs: median #{Float.round(median, 2)} ms; " <>
        "range #{Float.round(hd(values), 2)}–#{Float.round(List.last(values), 2)} ms"
    )
  end

  def measurement(nil, reason), do: %{value: nil, reason: reason}
  def measurement(value, _reason), do: %{value: value, reason: nil}
  def encode_line(value), do: JSON.encode!(safe(value)) <> "\n"
  def safe(value) when is_nil(value) or is_boolean(value) or is_number(value), do: value
  def safe(value) when is_atom(value), do: Atom.to_string(value)

  def safe(value) when is_binary(value),
    do: if(String.valid?(value), do: value, else: inspect(value))

  def safe(value) when is_tuple(value), do: value |> Tuple.to_list() |> Enum.map(&safe/1)
  def safe(value) when is_list(value), do: Enum.map(value, &safe/1)
  def safe(%_{} = value), do: value |> Map.from_struct() |> safe()

  def safe(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {safe_key(key), safe(item)} end)

  def safe(_value), do: nil
  defp safe_key(key) when is_atom(key) or is_binary(key), do: to_string(key)
  defp safe_key(key), do: JSON.encode!(safe(key))
  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp git(command, args) do
    case System.cmd("git", [command | args], stderr_to_stdout: true) do
      {output, 0} -> String.trim(output)
      _ -> nil
    end
  rescue
    ErlangError -> nil
  end

  defp dirty? do
    case System.cmd("git", ["status", "--porcelain"], stderr_to_stdout: true) do
      {output, 0} -> String.trim(output) != ""
      _ -> nil
    end
  rescue
    ErlangError -> nil
  end

  defp require!(true, _message), do: :ok
  defp require!(false, message), do: raise(message)
end
