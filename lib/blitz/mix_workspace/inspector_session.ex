defmodule Blitz.MixWorkspace.InspectorSession do
  @moduledoc false

  alias Blitz.{Command, LocalLock, ProcessExecution}
  alias Blitz.TestState.Probe

  @protocol "blitz-inspector-session-1"
  @limit 8 * 1024 * 1024
  @local_env ~w(MIX_ENV MIX_TARGET MIX_BUILD_PATH MIX_DEPS_PATH)

  def effective_env(command, opts) do
    Enum.reduce(command.env, Keyword.get_lazy(opts, :inherited_env, &System.get_env/0), fn
      {key, nil}, env -> Map.delete(env, key)
      {key, value}, env -> Map.put(env, key, value)
    end)
  end

  def retained?(table), do: :ets.member(table, :inspector_session)

  # Standalone snapshots use the same protocol, with an observation-local
  # lifetime. Live invocations pass the run's table and retain the session.
  def request(command, root, pair, request, script, opts, validate) do
    case opts[:session_owner] do
      nil ->
        standalone_request(command, root, pair, request, script, opts, validate)

      table ->
        request_in(table, command, root, pair, request, script, opts, validate)
    end
  end

  defp standalone_request(command, root, pair, request, script, opts, validate) do
    LocalLock.with_table(:blitz_inspector_session, fn table ->
      try do
        request_in(table, command, root, pair, request, script, opts, validate)
      after
        close(table)
      end
    end)
  end

  defp request_in(table, command, root, pair, request, script, opts, validate) do
    LocalLock.with_lock(table, __MODULE__, fn ->
      locked_request(table, command, root, pair, request, script, opts, validate)
    end)
  end

  defp locked_request(table, command, root, pair, request, script, opts, validate) do
    started = now()
    deadline = started + Keyword.get(opts, :inspector_timeout, 10_000)
    env = effective_env(command, opts)
    identity = {pair.identity, Map.drop(env, @local_env)}

    if :ets.member(table, :inspector_inflight) do
      increment(opts, :inspector_recycles, 1)
      close(table)
    end

    :ets.insert(table, {:inspector_inflight, self()})

    try do
      result =
        with {:ok, session} <-
               session(table, identity, root, command, pair, script, opts, deadline) do
          validated_exchange(table, session, root, env, request, opts, deadline, validate)
        end

      case result do
        {:ok, _decoded} -> :ets.delete(table, :inspector_inflight)
        _unknown -> increment(opts, :inspector_faults, 1)
      end

      result
    after
      increment(opts, :inspector_request_ms, now() - started)
      if :ets.member(table, :inspector_inflight), do: close(table)
    end
  end

  defp validated_exchange(table, session, root, env, request, opts, deadline, validate) do
    with {:ok, response} <- exchange(table, session, root, env, request, opts, deadline),
         {:ok, decoded} <- validate.(response),
         true <- decoded["toolchain"] == session.runtime do
      {:ok, decoded}
    else
      false -> {:unknown, :inspector_runtime_mismatch}
      unknown -> unknown
    end
  end

  defp session(table, identity, root, command, pair, script, opts, deadline) do
    case :ets.lookup(table, :inspector_session) do
      [{:inspector_session, %{identity: ^identity, directory: directory, pid: pid} = session}]
      when is_binary(directory) ->
        if Process.alive?(pid), do: {:ok, session}, else: {:unknown, :inspector_session_exit}

      _other ->
        if retained?(table) do
          increment(opts, :inspector_recycles, 1)
          close(table)
          :ets.insert(table, {:inspector_inflight, self()})
        end

        start(table, identity, root, command, pair, script, opts, deadline)
    end
  end

  defp start(table, identity, root, command, pair, script, opts, deadline) do
    if ProcessExecution.supported?() do
      context = Process.get({ProcessExecution, :cleanup_context})

      registry =
        if context, do: context.registry, else: :ets.new(:blitz_session_guards, [:set, :public])

      context = context || %{coordinator: nil, registry: registry}
      caller = self()
      token = make_ref()

      pid =
        spawn(fn ->
          receive do
            {^token, :start} ->
              Process.put({ProcessExecution, :cleanup_context}, context)
              launch(caller, token, root, command, pair, script, opts)
          after
            5_000 -> :ok
          end
        end)

      ref = Process.monitor(pid)
      :ets.insert(registry, {pid, pid, :worker})

      session = %{
        pid: pid,
        identity: identity,
        registry: registry,
        private_registry?: is_nil(context.coordinator),
        started: now(),
        counters: opts[:counters]
      }

      :ets.insert(table, {:inspector_session, session})
      if is_nil(context.coordinator), do: watch_owner(caller, pid)
      send(pid, {token, :start})

      result =
        receive do
          {^token, {:ok, directory}} ->
            handshake = Path.join(directory, "handshake.json")

            with {:ok, bytes} <- await_file(pid, handshake, deadline),
                 {:ok, %{"protocol" => @protocol, "runtime" => runtime}} <- JSON.decode(bytes),
                 true <-
                   is_map(runtime) and Enum.all?(~w(elixir otp erts), &is_binary(runtime[&1])) do
              session = Map.merge(session, %{directory: directory, runtime: runtime})
              :ets.insert(table, {:inspector_session, session})
              {:ok, session}
            else
              {:unknown, _reason} = unknown -> unknown
              _other -> {:unknown, :invalid_inspector_handshake}
            end

          {:DOWN, ^ref, :process, ^pid, _reason} ->
            {:unknown, :inspector_session_exit}
        after
          max(0, deadline - now()) -> {:unknown, :inspector_session_timeout}
        end

      Process.demonitor(ref, [:flush])
      result
    else
      {:unknown, :bounded_process_cleanup_unavailable}
    end
  end

  defp launch(caller, token, root, command, pair, script, opts) do
    Probe.with_temp(fn directory ->
      File.write!(Path.join(directory, "inspector.beam"), pair.inspector_beam, [
        :binary,
        :exclusive
      ])

      File.write!(Path.join(directory, "runtime.json"), JSON.encode!(pair.inspector_runtime), [
        :exclusive
      ])

      send(caller, {token, {:ok, directory}})

      child =
        Command.new(%{
          id: "blitz-mix-inspector",
          command: pair.elixir,
          args: [script, "--", directory],
          cd: root,
          env: launch_env(command, opts),
          resources: %{cpu: 1, memory_mib: 128}
        })

      ProcessExecution.run(child,
        timeout: :infinity,
        emit_output?: false,
        announce?: false,
        lifecycle_sink: fn
          :started, _fields -> increment(opts, :inspector_subprocesses, 1)
          _event, _fields -> :ok
        end
      )
    end)
  end

  defp launch_env(command, opts) do
    env = effective_env(command, opts)
    unset = for key <- Map.keys(System.get_env()), not Map.has_key?(env, key), do: {key, nil}
    Map.to_list(env) ++ unset
  end

  defp exchange(table, session, root, env, request, opts, deadline) do
    id = :ets.update_counter(table, :inspection_request, 1, {:inspection_request, 0})
    directory = Path.join(session.directory, Integer.to_string(id))
    File.mkdir!(directory)

    frame = %{
      "protocol" => @protocol,
      "id" => id,
      "root" => root,
      "environment" => Map.new(@local_env, &{&1, Map.get(env, &1)}),
      "request" => request
    }

    bytes = JSON.encode!(frame)
    increment(opts, :inspector_requests, 1)

    try do
      if byte_size(bytes) <= @limit do
        # Atomic rename is the frame delimiter; project stdout/stderr never
        # shares the control channel. Only one request is outstanding.
        temporary = Path.join(directory, "request.json")
        File.write!(temporary, bytes, [:binary, :exclusive])
        File.rename!(temporary, Path.join(session.directory, "request.json"))
        read_reply(session.pid, Path.join(directory, "response.json"), id, deadline)
      else
        {:unknown, :inspection_request_too_large}
      end
    after
      File.rm_rf(directory)
    end
  end

  defp read_reply(pid, path, id, deadline) do
    with {:ok, bytes} <- await_file(pid, path, deadline),
         {:ok, %{"protocol" => @protocol, "id" => ^id, "response" => response}} <-
           JSON.decode(bytes),
         true <- is_map(response) do
      {:ok, response}
    else
      {:unknown, _reason} = unknown -> unknown
      _other -> {:unknown, :invalid_inspector_frame}
    end
  end

  defp await_file(pid, path, deadline) do
    cond do
      now() >= deadline ->
        {:unknown, :inspector_session_timeout}

      not Process.alive?(pid) ->
        {:unknown, :inspector_session_exit}

      true ->
        case Probe.read(path, @limit) do
          {:unknown, {:probe_read, :enoent}} ->
            Process.sleep(5)
            await_file(pid, path, deadline)

          result ->
            result
        end
    end
  end

  defp watch_owner(owner, session) do
    spawn(fn ->
      owner_ref = Process.monitor(owner)
      session_ref = Process.monitor(session)

      receive do
        {:DOWN, ^owner_ref, :process, ^owner, _reason} -> Process.exit(session, :kill)
        {:DOWN, ^session_ref, :process, ^session, _reason} -> :ok
      end
    end)
  end

  # The session executor is an independently registered run worker. Wait for
  # its process-tree guardian, not merely its BEAM process, before freeing the
  # reservation or starting another session.
  def close(table) do
    :ets.delete(table, :inspector_inflight)

    case :ets.take(table, :inspector_session) do
      [{:inspector_session, session}] -> close_session(session)
      [] -> :ok
    end

    :ok
  end

  defp close_session(session) do
    monitor = Process.monitor(session.pid)
    Process.exit(session.pid, :kill)
    await_down(monitor, session.pid)

    increment([counters: session.counters], :inspector_process_ms, now() - session.started)

    if :ets.info(session.registry) != :undefined do
      release_session_registry(session)
    end
  end

  defp release_session_registry(session) do
    for {_key, guard, {:guard, owner}} <- :ets.tab2list(session.registry), owner == session.pid do
      await_down(Process.monitor(guard), guard)
    end

    :ets.delete(session.registry, session.pid)
    if session.private_registry?, do: :ets.delete(session.registry)
  end

  defp await_down(ref, pid) do
    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp increment(opts, key, amount) do
    if table = opts[:counters], do: :ets.update_counter(table, key, amount, {key, 0})
  rescue
    ArgumentError -> :ok
  end
end
