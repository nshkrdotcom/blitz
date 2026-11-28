defmodule Blitz.MixWorkspace.Acquisition do
  @moduledoc false

  alias Blitz.{Command, MixWorkspace}
  alias Blitz.MixWorkspace.{DependencyState, ProjectState}

  @spec needed?(map(), Command.t(), keyword()) ::
          {{:ok, :present} | {:missing, [term()]} | {:unknown, term()}, map()}
  def needed?(workspace, command, opts \\ []) do
    state = ProjectState.snapshot(workspace, command, opts)
    {materialization(command, state), state}
  end

  def materialization(command, state) do
    status = DependencyState.materialization(state, command)

    if match?({:unknown, _}, status) and DependencyState.known_prerequisite_missing?(state),
      do: {:missing, [:known_missing_acquisition_inputs]},
      else: status
  end

  @spec build!(map(), Command.t(), map()) :: Command.t()
  def build!(workspace, dependent, state) do
    workspace = MixWorkspace.load!(workspace)

    config =
      Map.get(workspace.tasks, :deps_get) ||
        Mix.raise(
          "dependency prerequisites are missing; configure a :deps_get task or set preflight?: false and bootstrap dependencies explicitly"
        )

    {command, explicit_env} =
      MixWorkspace.command_with_overrides(workspace, dependent.id, :deps_get, [])

    case DependencyState.acquisition_scope(state, dependent) do
      {:ok, scope} ->
        scoped_command!(config, command, explicit_env, dependent, state, scope)

      {:unknown, reason} ->
        Mix.raise(
          "cannot construct dependency preflight with unknown acquisition scope: #{inspect(reason)}; bootstrap explicitly or disable implicit preflight"
        )
    end
  end

  defp scoped_command!(config, command, explicit_env, dependent, state, scope) do
    validate_declared_scope!(config, explicit_env, scope)
    dependent_env = Map.new(dependent.env)
    env = Map.new(command.env)
    env = Map.merge(dependent_env, env)

    env =
      env
      |> Map.put("MIX_ENV", scope.env)
      |> Map.put("MIX_TARGET", scope.target)
      |> Map.put("MIX_DEPS_PATH", scope.deps_path)

    command = Command.new(%{command | cd: scope.root, env: Enum.sort(env)})

    case DependencyState.compatible_acquisition?(state, command) do
      :ok ->
        command

      {:error, message} ->
        Mix.raise(message)

      {:unknown, reason} ->
        Mix.raise(
          "configured :deps_get cannot provide a proven standard preflight: #{inspect(reason)}"
        )
    end
    |> require_standard_alias!(state)
  end

  defp validate_declared_scope!(config, explicit_env, scope) do
    configured_env = Map.get(config, :mix_env, :inherit)

    if configured_env not in [nil, :inherit] and to_string(configured_env) != scope.env,
      do:
        Mix.raise(
          "tasks.deps_get.mix_env conflicts with the dependent command; use :inherit for implicit acquisition"
        )

    env = Map.new(explicit_env)

    Enum.each(
      [{"MIX_ENV", scope.env}, {"MIX_TARGET", scope.target}, {"MIX_DEPS_PATH", scope.deps_path}],
      fn {key, expected} -> validate_environment_value!(env, key, expected, scope.root) end
    )
  end

  defp validate_environment_value!(env, key, expected, root) do
    case Map.fetch(env, key) do
      {:ok, value} ->
        actual =
          if key == "MIX_DEPS_PATH" and is_binary(value),
            do: Path.expand(value, root),
            else: value

        if actual != expected do
          Mix.raise("tasks.deps_get.env #{key} conflicts with the dependent acquisition scope")
        end

      :error ->
        :ok
    end
  end

  defp require_standard_alias!(command, state) do
    if "deps.get" in Map.get(state, :aliases, []),
      do:
        Mix.raise(
          "implicit preflight requires standard mix deps.get; the project overrides it with an alias"
        ),
      else: command
  end
end
