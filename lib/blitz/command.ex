defmodule Blitz.Command do
  @moduledoc "A command and its estimated demand on the shared resource budget."

  @enforce_keys [:id, :command]
  defstruct [
    :id,
    :command,
    :output_path,
    :__resolved_resources__,
    __resource_overrides__: %{},
    args: [],
    cd: nil,
    env: [],
    resources: %{}
  ]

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

  @doc "Resolve generic resource estimates by executable, independently of host size."
  @spec demand!(String.t(), keyword() | map()) :: demand()
  def demand!(executable, resources), do: demand!(executable, [], resources)

  @doc false
  @spec demand!(String.t(), [String.t()], keyword() | map()) :: demand()
  def demand!(executable, args, resources) do
    {cpu, memory} = profile(Path.basename(executable), args)
    defaults = %{cpu: cpu, memory_mib: memory, priority: 0}
    resources = Map.new(resources)
    demand = Map.merge(defaults, resources)

    if Map.keys(resources) -- Map.keys(defaults) == [] and valid_demand?(demand) do
      demand
    else
      raise ArgumentError, "invalid command resources: #{inspect(resources)}"
    end
  end

  defp profile("mix", [task | _]) when task in ["deps.get", "format"], do: {1, 256}
  defp profile("mix", [task | _]) when task in ["credo", "docs"], do: {1, 512}
  defp profile("mix", ["dialyzer" | _]), do: {2, 1536}
  defp profile("mix", _args), do: {2, 768}
  defp profile(name, _args) when name in ["elixir", "erl", "iex"], do: {1, 384}
  defp profile(_name, _args), do: {1, 128}

  defp valid_demand?(%{cpu: cpu, memory_mib: memory, priority: priority})
       when is_integer(cpu) and cpu > 0 and is_integer(memory) and memory > 0 and
              is_integer(priority),
       do: true

  defp valid_demand?(_), do: false

  defp normalize!(command) do
    executable = to_string(command.command)
    id = to_string(command.id)
    if executable == "" or id == "", do: raise(ArgumentError, "empty command or id")
    args = Enum.map(command.args, &to_string/1)
    overrides = overrides(command)
    demand = demand!(executable, args, overrides)

    %{
      command
      | id: id,
        command: executable,
        args: args,
        cd: optional_string(command.cd),
        output_path: optional_string(command.output_path),
        env: normalize_env(command.env),
        resources: demand,
        __resource_overrides__: overrides,
        __resolved_resources__: demand
    }
  end

  # Keep explicit overrides separately: a mapper changing argv should not turn
  # an inferred old profile into an explicit new one. Struct-update callers may
  # still override individual resolved fields; the differences are intentional.
  defp overrides(%{__resolved_resources__: nil, resources: resources}), do: Map.new(resources)

  defp overrides(command) do
    changed =
      command.resources
      |> Map.new()
      |> Enum.reject(fn {key, value} -> command.__resolved_resources__[key] == value end)
      |> Map.new()

    Map.merge(command.__resource_overrides__, changed)
  end

  @doc false
  def normalize_env(env) do
    env
    |> Enum.reduce(%{}, fn {key, value}, result ->
      Map.put(result, to_string(key), optional_string(value))
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp optional_string(nil), do: nil
  defp optional_string(value), do: to_string(value)
end
