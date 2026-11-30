defmodule Blitz.TestState.Probe do
  @moduledoc false

  alias Blitz.{Command, ProcessExecution}

  @limit 8 * 1024 * 1024

  @spec with_temp((String.t() -> term())) :: term()
  def with_temp(fun) do
    owner = self()
    token = make_ref()
    context = Process.get({ProcessExecution, :cleanup_context})
    guardian = spawn(fn -> guard_temporary_directory(owner, token, context) end)

    receive do
      {^token, {:ok, directory}} ->
        try do
          fun.(directory)
        after
          send(guardian, {token, :cleanup, owner})

          receive do
            {^token, :removed} -> :ok
          after
            1_000 -> :ok
          end
        end

      {^token, {:error, reason}} ->
        {:unknown, {:temporary_directory, reason}}
    after
      5_000 ->
        send(guardian, {token, :cleanup, owner})
        {:unknown, :temporary_directory_timeout}
    end
  end

  @spec execute(Command.t(), keyword()) :: {:ok, Blitz.Result.t()} | {:unknown, term()}
  def execute(command, opts \\ []) do
    if ProcessExecution.supported?() do
      result =
        ProcessExecution.run(command,
          timeout: Keyword.get(opts, :timeout, 10_000),
          emit_output?: false,
          prefix_output?: false,
          announce?: false
        )

      case result do
        %{exit_code: 0, failure_kind: nil} -> {:ok, result}
        %{failure_kind: kind, exit_code: code} -> {:unknown, {:probe_exit, kind, code}}
      end
    else
      {:unknown, :bounded_process_cleanup_unavailable}
    end
  rescue
    error -> {:unknown, {:probe_start, error.__struct__}}
  catch
    :exit, _reason -> {:unknown, :probe_worker_exit}
  end

  @spec capture(String.t(), [String.t()], String.t(), keyword()) ::
          {:ok, binary()} | {:unknown, term()}
  def capture(executable, args, cwd, opts \\ []) do
    command =
      Command.new(%{
        id: "blitz-observation",
        command: executable,
        args: args,
        cd: cwd,
        env: Keyword.get(opts, :env, []),
        resources: %{cpu: 1, memory_mib: 128}
      })

    ProcessExecution.capture(
      command,
      Keyword.get(opts, :timeout, 10_000),
      Keyword.get(opts, :limit, @limit)
    )
  end

  @spec read(String.t(), pos_integer()) :: {:ok, binary()} | {:unknown, term()}
  def read(path, limit \\ @limit) do
    with {:ok, stat} <- File.lstat(path),
         true <- stat.type == :regular and stat.size <= limit,
         {:ok, file} <- File.open(path, [:read, :binary]) do
      try do
        case IO.binread(file, limit + 1) do
          :eof -> {:ok, ""}
          bytes when is_binary(bytes) and byte_size(bytes) <= limit -> {:ok, bytes}
          bytes when is_binary(bytes) -> {:unknown, :probe_response_too_large}
          {:error, reason} -> {:unknown, {:probe_read, reason}}
        end
      after
        File.close(file)
      end
    else
      false -> {:unknown, :probe_response_too_large_or_not_regular}
      {:error, reason} -> {:unknown, {:probe_read, reason}}
    end
  end

  defp guard_temporary_directory(owner, token, context) do
    monitor = Process.monitor(owner)
    authorized? = register_cleanup(context, owner, monitor)
    if authorized?, do: make_temporary_directory(owner, token, monitor)
  end

  defp register_cleanup(nil, owner, _monitor), do: Process.alive?(owner)

  defp register_cleanup(%{coordinator: nil, registry: registry}, owner, _monitor) do
    :ets.insert(registry, {self(), self(), {:guard, owner}})
    Process.alive?(owner)
  rescue
    ArgumentError -> false
  end

  defp register_cleanup(context, owner, monitor) do
    if :ets.info(context.registry) != :undefined,
      do: :ets.insert(context.registry, {self(), self(), {:guard, owner}})

    coordinator = Process.monitor(context.coordinator)
    token = make_ref()
    send(context.coordinator, {:blitz_guard_register, self(), owner, token})

    authorized? =
      receive do
        {:blitz_guard_registered, ^token, :ok} -> Process.alive?(owner)
        {:blitz_guard_registered, ^token, :cancel} -> false
        {:DOWN, ^monitor, :process, ^owner, _} -> false
        {:DOWN, ^coordinator, :process, _, _} -> false
      end

    Process.demonitor(coordinator, [:flush])
    authorized?
  rescue
    ArgumentError -> false
  end

  defp make_temporary_directory(owner, token, monitor) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    directory = Path.join(System.tmp_dir!(), "blitz-observe-" <> suffix)

    case File.mkdir(directory) do
      :ok ->
        File.chmod(directory, 0o700)
        send(owner, {token, {:ok, directory}})
        await_cleanup(directory, monitor, owner, token)

      {:error, reason} ->
        send(owner, {token, {:error, reason}})
        Process.demonitor(monitor, [:flush])
    end
  end

  defp await_cleanup(directory, monitor, owner, token) do
    receive do
      {^token, :cleanup, ^owner} ->
        File.rm_rf(directory)
        Process.demonitor(monitor, [:flush])
        send(owner, {token, :removed})

      {:DOWN, ^monitor, :process, ^owner, _reason} ->
        File.rm_rf(directory)
    end
  end
end
