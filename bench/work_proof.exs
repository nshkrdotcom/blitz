defmodule Blitz.Bench.WorkProof do
  @moduledoc false

  alias Blitz.MixWorkspace
  alias Blitz.MixWorkspace.Impact
  alias Blitz.TestState.Store

  @scenarios ~w(workspace-cold workspace-warm workspace-dirty workspace-force)
  @runtime_keys ~w(MIX_ENV MIX_TARGET MIX_DEPS_PATH MIX_BUILD_PATH)

  def enabled?(opts),
    do:
      opts.scenario in @scenarios and opts.mode in ~w(baseline nominal) and
        opts.estimates == "defaults"

  # This fixture-only receipt is identical in both arms. It never changes the
  # project configuration, task argv, or launch environment. An observation
  # VM (empty argv) or a path dependency of another command cannot emit it.
  def install!(root, projects) do
    probe = ~S"""
    argv = System.argv()

    if argv in [["compile", "--warnings-as-errors"], ["test", "--seed", "0"]] and
         System.get_env("MIX_DEPS_PATH") == Path.join(__DIR__, "deps") do
      proof = Path.expand("../../.blitz/bench-proof", __DIR__)
      task = hd(argv)
      project = Path.basename(__DIR__)
      pid = to_string(:os.getpid())
      affinity =
        case File.read("/proc/self/status") do
          {:ok, bytes} ->
            case Regex.run(~r/^Cpus_allowed_list:\s*(.*)$/m, bytes) do
              [_, value] -> String.trim(value)
              _ -> nil
            end
          _ -> nil
        end

      receipt = %{
        project_path: "apps/" <> project,
        task: task,
        args: argv,
        cwd: File.cwd!(),
        env: Map.new(~w(MIX_ENV MIX_TARGET MIX_DEPS_PATH MIX_BUILD_PATH), &{&1, System.get_env(&1)}),
        hex_key_unset: is_nil(System.get_env("HEX_API_KEY")),
        mix_env: to_string(Mix.env()),
        target: to_string(Mix.target()),
        mix_executable: System.find_executable("mix"),
        elixir: System.version(),
        otp: System.otp_release(),
        erts: to_string(:erlang.system_info(:version)),
        schedulers: :erlang.system_info(:schedulers),
        schedulers_online: System.schedulers_online(),
        affinity: affinity
      }

      File.write!(Path.join(proof, "task-#{project}-#{task}-#{pid}.json"), JSON.encode!(receipt))
    end

    """

    for project <- projects do
      file = Path.join([root, project, "mix.exs"])
      File.write!(file, probe <> File.read!(file))
    end
  end

  def commands(config, projects, specs) do
    workspace = MixWorkspace.load!(config)

    for task <- specs, project <- projects do
      command =
        Blitz.command(
          id: project,
          command: "mix",
          args: MixWorkspace.task_args(config, task),
          cd: Path.expand(project, workspace.root),
          env: MixWorkspace.command_env(config, project, task),
          resources: workspace.tasks[task].resources
        )

      env = Map.new(command.env)
      requested = Map.new(@runtime_keys, &{&1, Map.get(env, &1, System.get_env(&1))})

      %{
        project_path: project,
        task: to_string(task),
        command: command.command,
        args: command.args,
        cwd: command.cd,
        env: requested,
        mix_env: requested["MIX_ENV"],
        target: requested["MIX_TARGET"] || "host",
        hex_key_unset: Map.has_key?(env, "HEX_API_KEY") and is_nil(env["HEX_API_KEY"]),
        mix_executable: System.find_executable("mix"),
        resources: command.resources
      }
    end
  end

  def inputs(root, projects) do
    files =
      ["mix.exs", ".formatter.exs"] ++
        Enum.flat_map(projects, fn project ->
          name = Path.basename(project)

          Enum.map(
            [
              "mix.exs",
              "mix.lock",
              ".formatter.exs",
              "README.md",
              "lib/#{name}.ex",
              "test/test_helper.exs",
              "test/#{name}_test.exs"
            ],
            &Path.join(project, &1)
          )
        end)

    Map.new(files, fn file ->
      value =
        case File.read(Path.join(root, file)) do
          {:ok, bytes} -> :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
          {:error, :enoent} -> nil
          {:error, reason} -> raise "cannot read fixture input #{file}: #{inspect(reason)}"
        end

      {file, value}
    end)
  end

  def cold?(root, projects) do
    Enum.all?(projects, fn project ->
      Enum.all?(["_build", "deps"], &(!File.exists?(Path.join([root, project, &1]))))
    end) and
      Enum.all?(
        ~w(test_state_v1 test_state_v2),
        &(!File.exists?(Path.join([root, ".blitz", &1])))
      )
  end

  def validate(fixture, outcome, candidate?, exact?) do
    expected = fixture.expected.execution_set
    commands = fixture.commands
    executed = Enum.filter(commands, &(key(&1) in expected))
    receipts = read_receipts(fixture.proof)
    records = outcome.records

    actual_keys = Enum.sort(Enum.map(receipts, &json_key/1))
    record_keys = Enum.sort(Enum.map(records, &key/1))
    reason = []
    reason = mismatch(reason, actual_keys == expected, "actual Mix child receipts differ")
    reason = mismatch(reason, record_keys == expected, "actual command records differ")

    reason =
      Enum.reduce(executed, reason, fn command, acc ->
        receipt = Enum.find(receipts, &(json_key(&1) == key(command)))
        record = Enum.find(records, &(key(&1) == key(command)))

        acc
        |> mismatch(
          valid_record?(record, command),
          "command identity/status differs for #{inspect(key(command))}"
        )
        |> mismatch(
          valid_receipt?(receipt, command),
          "child argv/env/runtime differs for #{inspect(key(command))}"
        )
      end)

    reason = mismatch(reason, valid_summaries?(fixture, outcome), "per-task summaries differ")

    reason =
      mismatch(
        reason,
        inputs(fixture.config[:root], fixture.projects) == fixture.inputs,
        "fixture input bytes changed"
      )

    reason =
      mismatch(reason, Enum.all?(commands, &built?/1), "required compiled fixture output missing")

    exact =
      if candidate? and exact? do
        exact_evidence(fixture, outcome)
      else
        %{
          status: if(candidate?, do: "not checked during prime", else: "v1 baseline"),
          entries: []
        }
      end

    reason =
      mismatch(
        reason,
        not candidate? or not exact? or exact.status == "passed",
        "current exact v2 evidence differs"
      )

    %{
      reasons: reason,
      commands: commands,
      receipts: Enum.sort_by(receipts, &json_key/1),
      actual_skip_set: Enum.sort(Enum.map(commands, &key/1) -- record_keys),
      exact_evidence: exact
    }
  end

  defp read_receipts(proof) do
    proof
    |> Path.join("task-*.json")
    |> Path.wildcard()
    |> Enum.map(&(File.read!(&1) |> JSON.decode!()))
  end

  defp key(record), do: [Map.get(record, :project_path), to_string(Map.get(record, :task))]
  defp json_key(receipt), do: [receipt["project_path"], receipt["task"]]

  defp valid_record?(nil, _command), do: false

  defp valid_record?(record, command) do
    record.command == command.command and record.args == command.args and
      Map.get(record, :cwd) == command.cwd and record.exit_code == 0 and
      is_nil(record.failure_kind) and record.status == "passed"
  end

  defp valid_receipt?(nil, _command), do: false

  defp valid_receipt?(receipt, command) do
    keys = [
      :project_path,
      :task,
      :args,
      :cwd,
      :env,
      :mix_env,
      :target,
      :hex_key_unset,
      :mix_executable
    ]

    Enum.all?(keys, &(receipt[to_string(&1)] == command[&1])) and
      receipt["elixir"] == System.version() and receipt["otp"] == System.otp_release() and
      receipt["erts"] == to_string(:erlang.system_info(:version)) and
      is_integer(receipt["schedulers_online"]) and receipt["schedulers_online"] > 0 and
      is_integer(receipt["schedulers"]) and receipt["schedulers"] >= receipt["schedulers_online"]
  end

  defp valid_summaries?(fixture, outcome) do
    expected = fixture.expected
    projects = length(fixture.projects)

    case outcome[:summaries] do
      [%{fast_skipped?: true, selected: 0, skipped: skipped, total: total}] ->
        expected.executed == 0 and skipped == expected.skipped and total == skipped

      summaries when is_list(summaries) ->
        length(summaries) == length(fixture.specs) and
          Enum.all?(Enum.zip(fixture.specs, summaries), fn {task, summary} ->
            selected = Enum.count(expected.execution_set, &(List.last(&1) == to_string(task)))

            summary.selected == selected and summary.skipped == projects - selected and
              summary.total == projects
          end)

      _ ->
        false
    end
  end

  defp built?(command) do
    app = Path.basename(command.project_path)
    module = "Elixir.#{String.capitalize(app)}.beam"
    File.regular?(Path.join([command.env["MIX_BUILD_PATH"], "lib", app, "ebin", module]))
  end

  # Only the candidate owns exact v2 identities. Inspect them after the timed
  # invocation using the read-only advisory path and the actual published index.
  defp exact_evidence(fixture, outcome) do
    latest =
      Map.new(fixture[:prime_records] || [], &{key(&1), &1})
      |> Map.merge(Map.new(outcome.records, &{key(&1), &1}))

    entries =
      for task <- fixture.specs,
          plan = Impact.plan(fixture.config, task, [], []),
          stage <- plan.stages,
          decision <- stage.decisions do
        identity = apply(Impact, :expected_identity, [decision])
        lookup = apply(Store, :lookup, [plan.store, identity])
        id = [decision.command.id, to_string(decision.task)]
        record = latest[id]

        passed =
          case lookup do
            {:ok, index} ->
              decision.decision == :skip and decision.coverage_source == :exact_task_state and
                index.status == "passed" and index.reusable == true and is_map(record) and
                record.status == "passed" and record.reusable == true and
                index.latest_result_id == record.result_id and
                index.task_state_hash == record.task_state_hash and
                index.command_hash == record.command_hash

            _ ->
              false
          end

        %{
          identity: identity,
          key: id,
          decision: decision.decision,
          coverage_source: decision.coverage_source,
          reason: decision.reason,
          index: lookup,
          passed: passed
        }
      end

    passed =
      Enum.sort(Enum.map(entries, & &1.key)) == Enum.sort(Enum.map(fixture.commands, &key/1)) and
        Enum.all?(entries, & &1.passed)

    %{status: if(passed, do: "passed", else: "failed"), entries: entries}
  end

  defp mismatch(reasons, true, _message), do: reasons
  defp mismatch(reasons, false, message), do: [message | reasons]
end
