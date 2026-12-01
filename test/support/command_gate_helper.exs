defmodule Blitz.TestSupport.CommandGate do
  @moduledoc false

  import ExUnit.Assertions

  # A watchdog for deadlocks or missing events, not a scheduling assertion.
  @watchdog 30_000

  def with_gate(fun) do
    {:ok, device} = StringIO.open("")
    owner = self()
    gate = spawn_link(fn -> relay(owner, device) end)

    try do
      fun.({gate, device})
    after
      monitor = Process.monitor(gate)
      send(gate, :stop)
      assert_receive {:DOWN, ^monitor, :process, ^gate, gate_reason}, @watchdog
      assert gate_reason == :normal
      StringIO.close(device)
    end
  end

  def command(id, label, exit_code \\ 0) do
    Blitz.command(
      id: id,
      command: "sh",
      args: ["-c", "printf '%s\\n' \"$0\"; exit #{exit_code}", label]
    )
  end

  def with_blocked_command(fun) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    vm = Blitz.TestSupport.IsolatedVM

    source = ~S"""
    [port, label] = System.argv()
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, String.to_integer(port), [:binary, active: false])
    IO.puts(label)
    :gen_tcp.recv(socket, 0, 30_000)
    """

    command =
      Blitz.command(
        id: "blocked",
        command: vm.executable(),
        args: vm.args(["-e", source, "--", Integer.to_string(port), "ready"])
      )

    try do
      fun.(command, listener)
    after
      :gen_tcp.close(listener)
    end
  end

  def with_connection(listener, fun) do
    {:ok, socket} = :gen_tcp.accept(listener, @watchdog)

    try do
      fun.(socket)
    after
      :gen_tcp.close(socket)
    end
  end

  def run({gate, _device}, fun) do
    task =
      Task.async(fn ->
        Process.group_leader(self(), gate)

        try do
          fun.()
        after
          send(gate, :invocation_finished)
        end
      end)

    ExUnit.Callbacks.on_exit(fn ->
      ref = Process.monitor(task.pid)
      if Process.alive?(task.pid), do: Process.exit(task.pid, :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}, @watchdog
    end)

    task
  end

  def starts(gate, labels) do
    launches = events(gate, :launch, labels)
    Enum.each(launches, fn {_label, token} -> release(token) end)
    events(gate, :ready, labels)
  end

  def start(gate, allowed) do
    {label, launch} = event(gate, :launch)
    assert label in allowed
    release(launch)
    {^label, ready} = event(gate, :ready)
    {label, ready}
  end

  defp events(gate, kind, labels) do
    events = Map.new(labels, fn _label -> event(gate, kind) end)
    assert Enum.sort(Map.keys(events)) == Enum.sort(labels)
    events
  end

  defp event(gate, kind) do
    assert {^kind, label, token} = next_event(gate)
    {label, token}
  end

  def completion(gate, id) do
    assert next_event(gate) == {:complete, id}
  end

  defp next_event({gate, _device}) do
    assert_receive {:command_gate, ^gate, event}, @watchdog

    if event == :invocation_finished,
      do: flunk("invocation finished before expected command event")

    event
  end

  def release({from, reply_as, reply}) do
    send(from, {:io_reply, reply_as, reply})
    :ok
  end

  def await(task), do: Task.await(task, @watchdog)

  def output({_gate, device}) do
    {_input, output} = StringIO.contents(device)
    output
  end

  # Gate both the launch announcement and the child's actual output. Each
  # worker has executed its OS command and delivered output before its ready
  # gate can be released. The runner cannot complete that worker while the
  # synchronous IO request is blocked. No scheduler timing is assumed.
  # StringIO handles the IO protocol and captures the actual emitted bytes.
  defp relay(owner, device) do
    receive do
      {:io_request, from, reply_as, request} ->
        {_input, before} = StringIO.contents(device)
        reply = forward(device, request)
        {_input, after_write} = StringIO.contents(device)

        chunk =
          binary_part(after_write, byte_size(before), byte_size(after_write) - byte_size(before))

        report(owner, chunk, {from, reply_as, reply})
        relay(owner, device)

      :invocation_finished ->
        send(owner, {:command_gate, self(), :invocation_finished})
        relay(owner, device)

      :stop ->
        :ok
    end
  end

  defp forward(device, request) do
    ref = make_ref()
    send(device, {:io_request, self(), ref, request})

    receive do
      {:io_reply, ^ref, reply} -> reply
    after
      @watchdog -> {:error, :timeout}
    end
  end

  defp report(owner, "==> " <> announcement, token) do
    label = announcement |> String.split() |> List.last()
    send(owner, {:command_gate, self(), {:launch, label, token}})
  end

  defp report(owner, "<== " <> announcement, token) do
    [id, _status] = String.split(announcement, ":", parts: 2)
    send(owner, {:command_gate, self(), {:complete, id}})
    release(token)
  end

  defp report(owner, chunk, token) do
    case String.split(chunk, " | ", parts: 2) do
      [_id, label] ->
        send(owner, {:command_gate, self(), {:ready, String.trim_trailing(label), token}})

      _other ->
        release(token)
    end
  end
end
