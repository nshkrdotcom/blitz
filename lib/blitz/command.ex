defmodule Blitz.Command do
  @moduledoc "A command and its estimated demand on the shared resource budget."

  @enforce_keys [:id, :command]
  defstruct [:id, :command, :output_path, args: [], cd: nil, env: [], resources: %{}]

  @type demand :: %{cpu: pos_integer(), memory_mib: pos_integer(), priority: integer()}
  @type t :: %__MODULE__{
          id: String.t(),
          command: String.t(),
          args: [String.t()],
          cd: String.t() | nil,
          env: [{String.t(), String.t() | nil}],
          output_path: String.t() | nil,
          resources: map()
        }

  @spec new(keyword() | map()) :: t()
  def new(%__MODULE__{} = command), do: normalize!(command)

  def new(attributes) do
    attributes = Map.new(attributes)
    normalize!(struct!(__MODULE__, attributes))
  end

  @doc "Resolve resource estimates, defaulting by executable rather than host size."
  @spec demand!(String.t(), keyword() | map()) :: demand()
  def demand!(executable, resources) do
    defaults =
      case Path.basename(executable) do
        "mix" -> %{cpu: 2, memory_mib: 768, priority: 0}
        name when name in ["elixir", "erl", "iex"] -> %{cpu: 1, memory_mib: 384, priority: 0}
        _ -> %{cpu: 1, memory_mib: 128, priority: 0}
      end

    resources = Map.new(resources)
    demand = Map.merge(defaults, resources)

    if Map.keys(resources) -- Map.keys(defaults) == [] and valid_demand?(demand) do
      demand
    else
      raise ArgumentError, "invalid command resources: #{inspect(resources)}"
    end
  end

  defp valid_demand?(%{cpu: cpu, memory_mib: memory, priority: priority})
       when is_integer(cpu) and cpu > 0 and is_integer(memory) and memory > 0 and
              is_integer(priority),
       do: true

  defp valid_demand?(_), do: false

  defp normalize!(command) do
    executable = to_string(command.command)
    id = to_string(command.id)
    if executable == "" or id == "", do: raise(ArgumentError, "empty command or id")

    %{
      command
      | id: id,
        command: executable,
        args: Enum.map(command.args, &to_string/1),
        cd: optional_string(command.cd),
        output_path: optional_string(command.output_path),
        env:
          Enum.map(command.env, fn {key, value} -> {to_string(key), optional_string(value)} end),
        resources: demand!(executable, command.resources)
    }
  end

  defp optional_string(nil), do: nil
  defp optional_string(value), do: to_string(value)
end
