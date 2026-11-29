defmodule Blitz.InspectorSessionTest do
  use ExUnit.Case, async: true

  import Blitz.TestSupport.DependencyFixture, only: [command: 2, fixture: 3, fixture: 4]
  alias Blitz.LocalLock
  alias Blitz.MixWorkspace.{Impact, InspectorSession, MixInspector}
  alias Blitz.TestState.{FileFingerprint, Store}
  alias Blitz.TestSupport.{Fixture, RunnerFixture, StateFixture}

  @moduletag timeout: 120_000
  @moduletag skip:
               if(Blitz.ProcessExecution.supported?(),
                 do: false,
                 else: "bounded child cleanup is unavailable"
               )
  @watchdog 30_000
  @protocol "blitz-inspector-session-1"

  setup do
    %{root: Fixture.temporary!("inspector-session")}
  end

  test "live transport rejects malformed frames and allows only a new session afterward", %{
    root: root
  } do
    fixture(root, "a", [])
    effective = command(root, "a")
    assert {:ok, pair} = MixInspector.toolchain(effective)

    faults = [
      malformed: :invalid_inspector_frame,
      truncated: :invalid_inspector_frame,
      oversized: :probe_response_too_large_or_not_regular,
      version: :invalid_inspector_frame,
      id: :invalid_inspector_frame,
      shape: :invalid_inspector_frame,
      handshake: :invalid_inspector_handshake,
      exit: :inspector_session_exit
    ]

    Enum.each(faults, fn {fault, reason} ->
      reject_frame(root, effective, pair, fault, reason)
    end)
  end

  test "stdout and stderr do not corrupt the response and different boot environments recycle", %{
    root: root
  } do
    fixture(root, "a", [],
      extra: ~s|test_paths: [System.get_env("BLITZ_SESSION_VARIANT", "unset")],|
    )

    mixfile = Path.join(root, "a/mix.exs")

    File.write!(
      mixfile,
      ~s|IO.puts("fixture stdout")\nIO.puts(:stderr, "fixture stderr")\n| <> File.read!(mixfile)
    )

    effective = command(root, "a")

    with_session(fn table, opts ->
      first = with_variant(effective, "one")
      second = with_variant(effective, "two")
      third = with_variant(effective, nil)

      assert_variant(first, opts, "one")
      original = retained_session(table)
      assert_variant(first, opts, "one")
      assert retained_session(table).pid == original.pid
      assert :ets.lookup_element(table, :inspector_subprocesses, 2) == 1

      assert_variant(second, opts, "two")
      assert_closed(original)
      replacement = retained_session(table)
      assert replacement.pid != original.pid

      assert_variant(third, opts, "unset")
      assert_closed(replacement)
      assert :ets.lookup_element(table, :inspector_subprocesses, 2) == 3
      assert :ets.lookup_element(table, :inspector_requests, 2) == 4
    end)
  end

  test "a reply produced after cancellation cannot be accepted by the next request", %{root: root} do
    fixture(root, "a", [])
    fixture(root, "b", [])
    marker = Path.join(root, "entered")
    release = Path.join(root, "release")
    gate_project(Path.join(root, "b/mix.exs"), marker, release)

    with_session(fn table, opts ->
      assert {:ok, _} = MixInspector.inspect(command(root, "a"), opts)
      old = retained_session(table)
      parent = self()

      {worker, ref} =
        spawn_monitor(fn ->
          send(parent, {:canceled_result, MixInspector.inspect(command(root, "b"), opts)})
        end)

      try do
        await_file(marker)
        assert :ets.lookup(table, :inspector_inflight) == [{:inspector_inflight, worker}]
        id = :ets.lookup_element(table, :inspection_request, 2)
        late = Path.join([old.directory, Integer.to_string(id), "response.json"])
        refute File.exists?(late)
        Process.exit(worker, :kill)
        assert_receive {:DOWN, ^ref, :process, ^worker, :killed}, @watchdog

        File.write!(release, "continue")
        await_file(late)

        assert %{"protocol" => @protocol, "id" => ^id, "response" => %{"status" => "ok"}} =
                 JSON.decode!(File.read!(late))

        refute_received {:canceled_result, _}

        assert {:ok, data} = MixInspector.inspect(command(root, "a"), opts)
        assert {:ok, canonical} = FileFingerprint.canonical_root(Path.join(root, "a"))
        assert data["paths"]["mix"] == Path.join(canonical, "mix.exs")
        assert_closed(old)
        refute File.exists?(late)
        assert :ets.lookup_element(table, :inspector_subprocesses, 2) == 2
        assert :ets.lookup_element(table, :inspector_recycles, 2) == 1
        refute :ets.member(table, :inspector_inflight)
      after
        if Process.alive?(worker), do: Process.exit(worker, :kill)
      end
    end)
  end

  test "killing a live Impact owner stops its real inspector and cannot publish evidence", %{
    root: root
  } do
    workspace = Path.join(root, "workspace")
    StateFixture.create_project(workspace, ".")
    marker = Path.join(root, "entered")
    gate_project(Path.join(workspace, "mix.exs"), marker, Path.join(root, "never-release"))
    config = impact_config(workspace)
    parent = self()

    {owner, owner_ref} =
      spawn_monitor(fn ->
        Impact.run_many_internal!(config, [:test], quiet_opts(),
          provider: RunnerFixture.provider(),
          event_sink: parent
        )
      end)

    try do
      assert_receive {:blitz_event, :run_started, %{scheduler: scheduler}}, @watchdog
      scheduler_ref = Process.monitor(scheduler)
      await_file(marker)
      session = invocation_session(owner)
      assert File.dir?(session.directory)
      [{key, guard, {:guard, _}}] = guards_for(session)
      assert key == guard
      guard_ref = Process.monitor(guard)
      os_pid = File.read!(marker)
      assert os_running?(os_pid)

      Process.exit(owner, :kill)
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, :killed}, @watchdog
      assert_receive {:DOWN, ^scheduler_ref, :process, ^scheduler, _}, @watchdog
      assert_receive {:DOWN, ^guard_ref, :process, ^guard, _}, @watchdog
      assert_closed(session)
      await_condition(fn -> not os_running?(os_pid) end, "inspector OS process remained alive")
      refute_received {:blitz_event, :admitted, %{kind: :command}}
      assert_no_evidence(workspace)
    after
      if Process.alive?(owner), do: Process.exit(owner, :kill)
    end
  end

  test "idle inspector reservation yields to an otherwise admissible real command", %{root: root} do
    workspace = Path.join(root, "workspace")
    StateFixture.create_project(workspace, ".")
    config = impact_config(workspace)
    # 384 MiB inspection reservation plus 256 MiB command exceeds this
    # deterministic admission ceiling. Neither individual demand exceeds it.
    opts = [runner_opts: [announce?: false, emit_output?: false, budget: [memory_mib: 512]]]

    assert [%{selected: 1, skipped: 0}] =
             Impact.run_many_internal!(config, [:test], opts,
               provider: RunnerFixture.provider(1000, 512),
               event_sink: self()
             )

    assert_received {:blitz_event, :admission_blocked, %{reason: :memory}}
    assert_received {:blitz_event, :admitted, %{kind: :command, memory_mib: 256, reserved: 256}}
    assert_received {:blitz_event, :impact_metrics, %{inspector_subprocesses: starts}}
    assert starts >= 1

    assert [%{selected: 0, skipped: 1}] =
             Impact.run_many_internal!(config, [:test], opts,
               provider: RunnerFixture.provider(1000, 512),
               event_sink: self()
             )

    assert_received {:blitz_event, :impact_metrics, %{inspector_subprocesses: 0}}
  end

  defp reject_frame(root, effective, pair, fault, reason) do
    script = Path.join(root, "fault-#{fault}.exs")
    marker = Path.join(root, "fault-#{fault}.json")
    File.write!(script, fault_script(fault, marker))
    parent = self()
    token = make_ref()

    with_session(fn table, opts ->
      result =
        InspectorSession.request(effective, effective.cd, pair, %{}, script, opts, fn decoded ->
          send(parent, {token, :validator_called})
          MixInspector.decode_response(JSON.encode!(decoded), effective.cd)
        end)

      assert result == {:unknown, reason}, "#{fault}: #{inspect(result)}"
      refute_received {^token, :validator_called}
      refute InspectorSession.retained?(table)
      refute :ets.member(table, :inspector_inflight)
      %{"directory" => directory, "pid" => os_pid} = JSON.decode!(File.read!(marker))
      await_condition(fn -> not File.exists?(directory) end, "fault session directory remained")
      await_condition(fn -> not os_running?(os_pid) end, "fault inspector OS process remained")
      assert {:ok, _} = MixInspector.inspect(effective, opts)
      assert :ets.lookup_element(table, :inspector_subprocesses, 2) == 2
    end)
  end

  defp fault_script(fault, marker) do
    """
    fault = #{inspect(fault)}
    directory = List.last(System.argv())
    protocol = #{inspect(@protocol)}
    File.write!(#{inspect(marker)}, JSON.encode!(%{"directory" => directory, "pid" => System.pid()}))
    runtime = %{"elixir" => System.version(), "otp" => System.otp_release(),
      "erts" => to_string(:erlang.system_info(:version))}
    handshake = %{"protocol" => if(fault == :handshake, do: "wrong", else: protocol), "runtime" => runtime}
    publish = fn path, bytes ->
      File.write!(path <> ".tmp", bytes, [:exclusive])
      File.rename!(path <> ".tmp", path)
    end
    publish.(Path.join(directory, "handshake.json"), JSON.encode!(handshake))
    path = Path.join(directory, "request.json")
    Stream.repeatedly(fn ->
      if File.regular?(path), do: true, else: (Process.sleep(5); false)
    end) |> Enum.find(& &1)
    request = JSON.decode!(File.read!(path))
    id = request["id"]
    if fault == :exit, do: System.halt(0)
    frame = %{"protocol" => protocol, "id" => id, "response" => %{}}
    bytes = case fault do
      :malformed -> "not json"
      :truncated -> ~s|{"protocol":|
      :oversized -> :binary.copy(" ", 8 * 1024 * 1024 + 1)
      :version -> JSON.encode!(%{frame | "protocol" => "wrong"})
      :id -> JSON.encode!(%{frame | "id" => id + 1})
      :shape -> JSON.encode!(%{frame | "response" => []})
    end
    publish.(Path.join([directory, Integer.to_string(id), "response.json"]), bytes)
    receive do
      :never -> :ok
    end
    """
  end

  defp with_session(fun) do
    LocalLock.with_table(:inspector_boundary_test, fn table ->
      try do
        fun.(table, session_owner: table, counters: table, inspector_timeout: @watchdog)
      after
        InspectorSession.close(table)
      end
    end)
  end

  defp retained_session(table), do: :ets.lookup_element(table, :inspector_session, 2)

  defp with_variant(command, value) do
    %{command | env: [{"BLITZ_SESSION_VARIANT", value} | command.env]}
  end

  defp assert_variant(command, opts, variant) do
    assert {:ok, data} = MixInspector.inspect(command, opts)
    assert {:ok, canonical} = FileFingerprint.canonical_root(command.cd)
    assert data["paths"]["test"] == [Path.join(canonical, variant)]
  end

  defp gate_project(mixfile, marker, release) do
    prefix = """
    File.write!(#{inspect(marker <> ".tmp")}, System.pid())
    File.rename!(#{inspect(marker <> ".tmp")}, #{inspect(marker)})
    Stream.repeatedly(fn ->
      if File.exists?(#{inspect(release)}), do: true, else: (Process.sleep(5); false)
    end) |> Enum.find(& &1)
    """

    File.write!(mixfile, prefix <> File.read!(mixfile))
  end

  defp impact_config(root) do
    bin = Path.expand("../../bin", to_string(:code.lib_dir(:mix)))
    path = bin <> ":" <> (System.get_env("PATH") || "")
    env = [{"PATH", path} | Fixture.child_env()]

    [
      root: root,
      projects: ["."],
      tasks: [
        test: [
          args: ["test", "--seed", "0"],
          mix_env: "test",
          env: env,
          preflight?: false,
          resources: [cpu: 1, memory_mib: 256]
        ]
      ]
    ]
  end

  defp quiet_opts, do: [runner_opts: [announce?: false, emit_output?: false]]

  defp invocation_session(owner) do
    table =
      Enum.find(:ets.all(), fn table ->
        :ets.info(table, :owner) == owner and :ets.info(table, :name) == :blitz_impact_context
      end)

    assert table
    retained_session(table)
  end

  defp guards_for(session) do
    for {key, pid, {:guard, owner}} <- :ets.tab2list(session.registry),
        owner == session.pid,
        do: {key, pid, {:guard, owner}}
  end

  defp assert_no_evidence(root) do
    store = Store.new(root)
    assert Path.wildcard(Path.join(store.root, "inspection/*.json")) == []
    assert Path.wildcard(Path.join(store.root, "indexes/by_task_state/*.json")) == []
    # A killed lease owner is not a reason to steal or automatically recover.
    assert File.dir?(Path.join(store.root, ".lease"))
  end

  defp assert_closed(session) do
    await_condition(
      fn -> not Process.alive?(session.pid) end,
      "inspector executor remained alive"
    )

    await_condition(fn -> not File.exists?(session.directory) end, "inspector directory remained")
  end

  defp os_running?(pid) do
    assert pid =~ ~r/^\d+$/
    {status, code} = System.cmd("ps", ["-o", "stat=", "-p", pid], stderr_to_stdout: true)
    code == 0 and not String.starts_with?(String.trim(status), "Z")
  end

  defp await_file(path), do: await_condition(fn -> File.regular?(path) end, "missing #{path}")

  defp await_condition(fun, message) do
    await_condition(fun, message, System.monotonic_time(:millisecond) + @watchdog)
  end

  defp await_condition(fun, message, deadline) do
    unless fun.() do
      assert System.monotonic_time(:millisecond) < deadline, message
      Process.sleep(5)
      await_condition(fun, message, deadline)
    end

    :ok
  end
end
