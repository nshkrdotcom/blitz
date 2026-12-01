defmodule Blitz.MixWorkspace do
  @moduledoc """
  Plan isolated Mix commands for a workspace. Task configuration describes
  resource demand; Blitz owns admission and hardware discovery.
  """

  alias Blitz.{Command, ProcessExecution}
  alias Blitz.MixWorkspace.DependencyState

  @default_isolation %{
    deps_path: true,
    build_path: true,
    hex_home: nil,
    unset_env: ["HEX_API_KEY"]
  }

  @type task_name :: atom()
  @type workspace_config :: keyword() | map()
  @type stage :: %{task: task_name(), commands: [Command.t()]}

  @doc "Load and normalize the workspace configuration."
  def load!(config \\ Mix.Project.config()) do
    config = Map.new(config)

    workspace =
      case config do
        %{blitz_workspace: value} -> Map.new(value)
        %{tasks: _} -> config
        _ -> Mix.raise("missing :blitz_workspace configuration in mix.exs")
      end

    validate_keys!(
      workspace,
      [:root, :projects, :tasks, :isolation, :inputs, :env_inputs],
      "workspace"
    )

    env_inputs = environment_inputs!(Map.get(workspace, :env_inputs, :all))

    %{
      root: workspace |> Map.get(:root, File.cwd!()) |> to_string() |> Path.expand(),
      projects: Enum.map(Map.get(workspace, :projects, ["."]), &to_string/1),
      inputs: path_list!(Map.get(workspace, :inputs, [])),
      env_inputs: env_inputs,
      tasks:
        Map.new(Map.fetch!(workspace, :tasks), fn {name, task} ->
          unless is_atom(name), do: Mix.raise("workspace task names must be atoms")
          {name, normalize_task!(name, task, env_inputs)}
        end),
      isolation: normalize_isolation!(Map.get(workspace, :isolation, []))
    }
  end

  @doc "Return the workspace root."
  def root_dir(config \\ Mix.Project.config()), do: load!(config).root

  @doc "Return project paths in stable configured order."
  def project_paths(config \\ Mix.Project.config()), do: config |> load!() |> paths()

  @doc "Return project paths other than the workspace root."
  def package_paths(config \\ Mix.Project.config()),
    do: Enum.reject(project_paths(config), &(&1 == "."))

  @doc "Resolve child task arguments, preserving explicit color flags."
  def task_args(config, task, extra_args \\ []),
    do: config |> load!() |> task!(task) |> arguments(extra_args)

  @doc "Return the isolated environment for one project/task pair."
  def command_env(config, project_path, task) do
    workspace = load!(config)
    environment(workspace, project_path, task, task!(workspace, task))
  end

  @doc """
  Build stages for a workspace task and confirmed missing dependency preflight.
  Default planning reads literal configuration and filesystem state; tasks with
  `preflight?: :inspect` explicitly enable bounded isolated dynamic discovery.
  """
  @spec plan(workspace_config(), task_name(), [String.t()]) :: [stage()]
  def plan(config, task, args \\ []) do
    workspace = load!(config)
    plan_until(workspace, task, args, DependencyState.deadline(:infinity), paths(workspace))
  end

  @doc false
  def plan_until(workspace, task, args, deadline, projects, opts \\ []) do
    task_config = task!(workspace, task)

    mapped =
      Enum.map(projects, fn project ->
        command = workspace |> build_command(project, task, task_config, args)
        {project, map_command(command, opts[:command_mapper])}
      end)

    commands = Enum.map(mapped, &elem(&1, 1))
    ids = Enum.map(commands, & &1.id)
    if ids != Enum.uniq(ids), do: raise(ArgumentError, "duplicate mapped command id in stage")

    preflight =
      if task_config.preflight? do
        inspect? = opts[:inspect?] == true or task_config.preflight? == :inspect

        preflight(
          workspace,
          mapped,
          deadline,
          opts[:runner] || [],
          inspect?,
          opts[:command_mapper]
        )
      else
        []
      end

    [%{task: :deps_get, commands: preflight}, %{task: task, commands: commands}]
    |> Enum.reject(&(&1.commands == []))
  end

  @doc "Run a task in the current Mix workspace."
  def run!(task, args) when is_atom(task), do: run!(load!(), task, args)

  @doc "Run a configured task through the common scheduler."
  def run!(config, task, args, opts \\ []) do
    workspace = load!(config)
    deadline = DependencyState.deadline(Keyword.get(opts, :timeout, :infinity))

    workspace
    |> plan_until(task, args, deadline, paths(workspace), runner: opts)
    |> Blitz.run!(Keyword.put_new(opts, :fail_fast?, true))

    :ok
  end

  @doc "Resolve a CLI task name without creating atoms."
  def resolve_task_name!(config, task_name) when is_binary(task_name) do
    tasks = config |> load!() |> Map.fetch!(:tasks) |> Map.keys()

    Enum.find(tasks, &(Atom.to_string(&1) == task_name)) ||
      Mix.raise(
        "unknown Blitz workspace task #{inspect(task_name)}. Configured tasks: #{Enum.join(Enum.sort(tasks), ", ")}"
      )
  end

  @doc "Build a deterministic, byte-bounded name for a project-local resource."
  def hashed_project_name(base_name, project_path, opts \\ []) do
    max_bytes = Keyword.get(opts, :max_bytes, 63)
    hash_bytes = Keyword.get(opts, :hash_bytes, 8)

    unless is_integer(hash_bytes) and hash_bytes in 1..64 and is_integer(max_bytes) and
             max_bytes > hash_bytes,
           do: raise(ArgumentError, "invalid project name byte limits")

    slug =
      project_path
      |> String.replace(".", "workspace")
      |> String.replace(~r/[^a-zA-Z0-9]+/u, "_")
      |> String.trim("_")
      |> String.downcase()

    hash =
      :crypto.hash(:sha256, project_path)
      |> Base.encode16(case: :lower)
      |> binary_part(0, hash_bytes)

    suffix = trim_bytes(slug, max_bytes - hash_bytes - 1) |> String.trim_trailing("_")

    suffix =
      if suffix == "",
        do: hash,
        else: suffix <> "_" <> hash

    base =
      trim_bytes(base_name, max(max_bytes - byte_size(suffix) - 1, 0))
      |> String.trim_trailing("_")

    if base == "", do: suffix, else: base <> "_" <> suffix
  end

  defp trim_bytes(text, maximum) do
    size = min(byte_size(text), maximum)
    text |> binary_part(0, size) |> String.replace_invalid("")
  end

  defp paths(workspace) do
    paths =
      workspace.projects
      |> Enum.flat_map(fn spec ->
        absolute = Path.expand(spec, workspace.root)

        matches =
          if String.contains?(spec, ["*", "?", "["]),
            do: Path.wildcard(absolute),
            else: [absolute]

        matches
        |> Enum.filter(&File.regular?(Path.join(&1, "mix.exs")))
        |> Enum.map(&Path.relative_to(&1, workspace.root))
      end)
      |> Enum.uniq()

    physical = Enum.map(paths, &canonical_path(Path.expand(&1, workspace.root)))
    if physical != Enum.uniq(physical), do: Mix.raise("project paths contain filesystem aliases")
    paths
  end

  defp normalize_task!(name, config, default_env_inputs) do
    config = Map.new(config)

    validate_keys!(
      config,
      [
        :args,
        :color,
        :env,
        :mix_env,
        :preflight?,
        :resources,
        :requires,
        :inputs,
        :required_outputs,
        :evidence,
        :read_only?,
        :env_inputs
      ],
      "tasks.#{name}"
    )

    mix_env = Map.get(config, :mix_env, :inherit)
    args = Enum.map(Map.fetch!(config, :args), &to_string/1)
    resources = Map.new(Map.get(config, :resources, %{}))
    _ = Command.demand!("mix", args, resources)
    if args == [], do: Mix.raise("tasks.#{name} needs Mix task arguments")
    read_only = Map.get(config, :read_only?)
    unless is_nil(read_only) or is_boolean(read_only), do: Mix.raise("read_only? must be boolean")
    evidence = Map.get(config, :evidence)
    unless is_nil(evidence) or is_binary(evidence), do: Mix.raise("evidence must be a string")

    %{
      args: args,
      color: boolean!(config, :color, false),
      env: Map.get(config, :env),
      mix_env: if(mix_env in [nil, :inherit], do: :inherit, else: to_string(mix_env)),
      preflight?: preflight_mode!(Map.get(config, :preflight?, name != :deps_get)),
      resources: resources,
      requires: path_list!(Map.get(config, :requires, [])),
      inputs: path_list!(Map.get(config, :inputs, [])),
      required_outputs: path_list!(Map.get(config, :required_outputs, [])),
      read_only?: read_only,
      evidence: evidence,
      env_inputs: environment_inputs!(Map.get(config, :env_inputs, default_env_inputs))
    }
  end

  defp normalize_isolation!(config) do
    config = Map.new(config)
    validate_keys!(config, Map.keys(@default_isolation), "isolation")
    isolation = Map.merge(@default_isolation, config)
    %{isolation | unset_env: Enum.map(isolation.unset_env, &to_string/1)}
  end

  defp task!(workspace, name) do
    Map.get(workspace.tasks, name) ||
      Mix.raise(
        "unknown workspace task #{inspect(name)}. Configured tasks: #{Enum.join(Enum.sort(Map.keys(workspace.tasks)), ", ")}"
      )
  end

  defp arguments(config, extra_args) do
    color =
      config.color and
        not Enum.any?(config.args ++ extra_args, &(&1 in ["--color", "--no-color"]))

    config.args ++ if(color, do: ["--color"], else: []) ++ extra_args
  end

  defp environment(workspace, project_path, task, config) do
    project_root = Path.expand(project_path, workspace.root)
    isolation = workspace.isolation
    mix_env = if config.mix_env == :inherit, do: to_string(Mix.env()), else: config.mix_env

    pairs = [
      {true, "MIX_ENV", mix_env},
      {isolation.deps_path, "MIX_DEPS_PATH", Path.join(project_root, "deps")},
      {isolation.build_path, "MIX_BUILD_PATH", Path.join(project_root, "_build/#{mix_env}")}
    ]

    env = for {enabled, key, value} <- pairs, enabled, do: {key, value}

    env =
      if isolation.hex_home,
        do: env ++ [{"HEX_HOME", Path.expand(isolation.hex_home, project_root)}],
        else: env

    context = %{
      project_path: project_path,
      project_root: project_root,
      root: workspace.root,
      task: task,
      task_config: config
    }

    env ++ Enum.map(isolation.unset_env, &{&1, nil}) ++ callback_env(config.env, context)
  end

  defp callback_env(nil, _context), do: []
  defp callback_env(fun, context) when is_function(fun, 1), do: normalize_env(fun.(context))

  defp callback_env({module, function}, context),
    do: normalize_env(apply(module, function, [context]))

  defp callback_env({module, function, args}, context),
    do: normalize_env(apply(module, function, [context | args]))

  defp callback_env(other, _context),
    do: Mix.raise("expected task env callback to be a function or MFA, got: #{inspect(other)}")

  defp normalize_env(env),
    do:
      Enum.map(env, fn {key, value} ->
        {to_string(key), if(is_nil(value), do: nil, else: to_string(value))}
      end)

  defp preflight_mode!(mode) when mode in [true, false, :inspect], do: mode
  defp preflight_mode!(_), do: Mix.raise("preflight? must be boolean or :inspect")

  defp map_command(command, nil), do: command

  defp map_command(command, mapper) when is_function(mapper, 1),
    do: Command.new(mapper.(command))

  defp preflight(workspace, mapped, deadline, runner, inspect?, mapper) do
    mapped
    |> Enum.filter(fn {_project, target} ->
      acquisition_status(target, deadline, runner, inspect?) == :needed
    end)
    |> Enum.map(fn {project, target} ->
      acquire =
        workspace
        |> build_command(project, :deps_get, task_config(workspace, :deps_get), [])
        |> map_command(mapper)

      # Map each original command once. Automatic acquisition must use the
      # target's actual context and scheduler identity, not transform it again.
      # Keep acquisition-only environment keys; target overrides/removals win.
      env = Map.merge(Map.new(acquire.env), Map.new(target.env))
      %{acquire | id: target.id, cd: target.cd, env: Command.normalize_env(env)}
    end)
  end

  @doc false
  def acquisition_status(command, deadline, runner, inspect?) do
    options = Map.new(runner) |> Map.put_new(:emit_output?, true)
    actual = %{command | env: ProcessExecution.child_env(command, options)}
    DependencyState.acquisition_status(actual, deadline, inspect?)
  end

  defp build_command(workspace, project, task, config, args) do
    Blitz.command(
      id: project,
      command: "mix",
      args: arguments(config, args),
      cd: Path.expand(project, workspace.root),
      env: environment(workspace, project, task, config),
      resources: config.resources,
      requires: config.requires
    )
  end

  @doc false
  def task_config(workspace, :deps_get) do
    Map.get_lazy(workspace.tasks, :deps_get, fn ->
      normalize_task!(:deps_get, [args: ["deps.get"], preflight?: false], workspace.env_inputs)
    end)
  end

  def task_config(workspace, task), do: task!(workspace, task)

  defp path_list!(paths) when is_list(paths) do
    unless Enum.all?(paths, &(is_binary(&1) and &1 != "")),
      do: Mix.raise("expected nonempty path strings")

    paths
  end

  defp path_list!(_), do: Mix.raise("expected a list of paths")

  defp environment_inputs!(:all), do: :all

  defp environment_inputs!({:except, names}), do: {:except, environment_names!(names)}

  defp environment_inputs!(names) when is_list(names), do: environment_names!(names)

  defp environment_inputs!(_),
    do: Mix.raise("env_inputs must be :all, a list of names, or {:except, names}")

  defp environment_names!(names) when is_list(names) do
    unless Enum.all?(
             names,
             &(is_binary(&1) and &1 != "" and
                 not String.contains?(&1, ["=", <<0>>]))
           ),
           do: Mix.raise("env_inputs must contain nonempty environment variable names")

    names |> Enum.uniq() |> Enum.sort()
  end

  defp environment_names!(_), do: Mix.raise("env_inputs must contain a list of names")

  @doc false
  def canonical_path(path), do: resolve_path(Path.split(Path.expand(path)), nil, 40)

  defp resolve_path([], path, _), do: path
  defp resolve_path([part | rest], nil, limit), do: resolve_path(rest, part, limit)

  defp resolve_path([part | rest], parent, limit) do
    path = Path.join(parent, part)

    case File.read_link(path) do
      {:ok, target} when limit > 0 ->
        resolve_path(Path.split(Path.expand(target, parent)) ++ rest, nil, limit - 1)

      {:ok, _} ->
        raise ArgumentError, "too many symbolic links: #{path}"

      {:error, reason} when reason in [:einval, :enoent, :enotdir, :enotsup] ->
        resolve_path(rest, path, limit)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "resolve path", path: path
    end
  end

  defp boolean!(config, key, default) do
    value = Map.get(config, key, default)
    unless is_boolean(value), do: Mix.raise("#{key} must be boolean")
    value
  end

  defp validate_keys!(config, allowed, context) do
    case Map.keys(config) -- allowed do
      [] ->
        :ok

      keys ->
        label = if length(keys) == 1, do: "key", else: "keys"

        Mix.raise(
          "unknown #{context} config #{label} #{Enum.map_join(keys, ", ", &inspect/1)}. " <>
            "Supported keys: #{Enum.join(Enum.sort(allowed), ", ")}"
        )
    end
  end
end
