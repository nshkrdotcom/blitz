defmodule Blitz.Command do
  @moduledoc "A command and its estimated demand on the shared resource budget."

  @enforce_keys [:id, :command]
  defstruct [
    :id,
    :command,
    :output_path,
    args: [],
    cd: nil,
    env: [],
    resources: %{},
    inferred_resources: %{},
    requires: []
  ]

  @type demand :: %{cpu: number(), memory_mib: pos_integer(), priority: integer()}
  @type t :: %__MODULE__{
          id: String.t(),
          command: String.t(),
          args: [String.t()],
          cd: String.t() | nil,
          env: [{String.t(), String.t() | nil}],
          output_path: String.t() | nil,
          resources: map(),
          inferred_resources: map(),
          requires: [String.t()]
        }

  @doc "Build or validate a command. Resources are resolved against its current argv."
  @spec new(keyword() | map()) :: t()
  def new(%__MODULE__{} = command), do: normalize!(command)
  def new(attributes), do: normalize!(struct!(__MODULE__, Map.new(attributes)))

  @doc "Resolve advisory resource estimates, independently of host size."
  @spec demand!(String.t(), keyword() | map()) :: demand()
  @spec demand!(String.t(), [String.t()], keyword() | map()) :: demand()
  def demand!(executable, args \\ [], resources) do
    {cpu, memory} = profile(Path.basename(executable), args)
    defaults = %{cpu: cpu, memory_mib: memory, priority: 0}
    resources = Map.new(resources)
    demand = Map.merge(defaults, resources)

    unless Map.keys(resources) -- Map.keys(defaults) == [] and valid_demand?(demand),
      do: raise(ArgumentError, "invalid command resources: #{inspect(resources)}")

    demand
  end

  defp profile("mix", [task | _]) when task in ["deps.get", "format"], do: {1, 256}
  defp profile("mix", [task | _]) when task in ["credo", "docs"], do: {1, 512}
  defp profile("mix", ["dialyzer" | _]), do: {2, 1536}
  defp profile("mix", _args), do: {2, 768}
  defp profile(name, _args) when name in ["elixir", "erl", "iex"], do: {1, 384}
  defp profile(_name, _args), do: {1, 128}

  defp valid_demand?(%{cpu: cpu, memory_mib: memory, priority: priority}) do
    is_number(cpu) and cpu >= 0.001 and is_integer(memory) and memory > 0 and
      is_integer(priority)
  end

  @doc false
  def normalize_env(env) do
    env
    |> Map.new(fn {key, value} -> {to_string(key), optional_string(value)} end)
    |> Enum.sort()
  end

  @doc false
  def missing_requirements(command) do
    Enum.reject(command.requires, fn path ->
      path = Path.expand(path, command.cd || File.cwd!())
      File.regular?(path) or File.dir?(path)
    end)
  end

  defp normalize!(command) do
    executable = to_string(command.command)
    id = to_string(command.id)
    if executable == "" or id == "", do: raise(ArgumentError, "empty command or id")
    args = Enum.map(command.args, &to_string/1)

    # Expose resolved estimates as before. Track only inferred defaults so
    # re-normalization after a command mapper can profile new argv without
    # dropping explicit overrides, including overrides equal to a default.
    overrides =
      Map.new(command.resources)
      |> Map.reject(fn {key, value} ->
        Map.fetch(command.inferred_resources, key) == {:ok, value}
      end)

    resources = demand!(executable, args, overrides)

    %{
      command
      | id: id,
        command: executable,
        args: args,
        cd: optional_string(command.cd),
        output_path: optional_string(command.output_path),
        env: normalize_env(command.env),
        resources: resources,
        inferred_resources: Map.drop(resources, Map.keys(overrides)),
        requires: Enum.map(command.requires, &to_string/1)
    }
  end

  defp optional_string(nil), do: nil
  defp optional_string(value), do: to_string(value)
end
