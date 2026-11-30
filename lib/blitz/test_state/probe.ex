defmodule Blitz.TestState.Probe do
  @moduledoc false

  alias Blitz.{Cleanup, Command, ProcessExecution}

  @limit 8 * 1024 * 1024

  @spec with_temp((String.t() -> term())) :: term()
  def with_temp(fun) do
    token = make_ref()
    context = Process.get({ProcessExecution, :cleanup_context})

    {guardian, monitor} =
      Cleanup.start(context, fn owner, owner_ref, coordinator_ref ->
        make_temporary_directory(owner, token, owner_ref, coordinator_ref)
      end)

    try do
      await_temporary_directory(guardian, monitor, token, fun)
    after
      Process.demonitor(monitor, [:flush])
    end
  end

  @spec execute(Command.t(), keyword()) :: {:ok, Blitz.Result.t()} | {:unknown, term()}
  def execute(command, opts \\ []) do
    if group = ProcessExecution.group_tools() do
      result =
        ProcessExecution.run(command,
          group: group,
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

  defp await_temporary_directory(guardian, monitor, token, fun) do
    receive do
      {^token, {:ok, directory}} ->
        try do
          fun.(directory)
        after
          remove_temporary_directory(guardian, monitor, token)
        end

      {^token, {:error, reason}} ->
        {:unknown, {:temporary_directory, reason}}

      {:DOWN, ^monitor, :process, ^guardian, reason} ->
        {:unknown, {:temporary_directory, reason}}
    after
      5_000 ->
        send(guardian, {token, :cleanup, self()})
        {:unknown, :temporary_directory_timeout}
    end
  end

  defp remove_temporary_directory(guardian, monitor, token) do
    send(guardian, {token, :cleanup, self()})

    receive do
      {^token, :removed} -> :ok
      {:DOWN, ^monitor, :process, ^guardian, _reason} -> :ok
    after
      1_000 -> :ok
    end
  end

  defp make_temporary_directory(owner, token, monitor, coordinator_ref) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    directory = Path.join(System.tmp_dir!(), "blitz-observe-" <> suffix)

    case File.mkdir(directory) do
      :ok ->
        File.chmod(directory, 0o700)
        send(owner, {token, {:ok, directory}})
        await_cleanup(directory, monitor, coordinator_ref, owner, token)

      {:error, reason} ->
        send(owner, {token, {:error, reason}})
    end
  end

  defp await_cleanup(directory, monitor, coordinator_ref, owner, token) do
    receive do
      {^token, :cleanup, ^owner} ->
        File.rm_rf(directory)
        send(owner, {token, :removed})

      {:DOWN, ref, :process, _pid, _reason} when ref in [monitor, coordinator_ref] ->
        File.rm_rf(directory)
    end
  end
end
