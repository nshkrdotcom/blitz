defmodule Blitz.MixWorkspace do
  @moduledoc """
  Plan isolated Mix commands for a workspace. Task configuration describes
  resource demand; Blitz owns admission and hardware discovery.

  Configure `:root`, ordered `:projects`, `:tasks`, and optional `:isolation`.
  Tasks accept `:args`, `:color`, `:env`, `:mix_env`, `:preflight?`, partial
  `:resources`, `:cache?`, `:cache_key`, `:read_only?`, and `:required_outputs`. Environment overrides use last-wins
  semantics, including nil unsets. A function/MFA environment callback needs a
  nonempty semantic key before impact evidence can be reused.

  `run!/4` forwards the same options as `Blitz.run/2`, defaults `fail_fast?` to
  true, and returns `:ok`. `plan/3` creates normal stage plans, with a standard
  acquisition preflight only for positively missing applicable dependencies.
  Ordinary preflight observations require known memory headroom for their
  reservation. With less headroom, the requested task runs without preflight.
  `Blitz.MixWorkspace.Impact` adds exact validation evidence and resolves its
  conditional preflight slots again at execution readiness.

  Default isolation sets project-local dependency/build paths, inherits the
  standard Hex home, and clears `HEX_API_KEY`. Consumers remain responsible for
  any shared databases, ports or mutable external artifacts.
  """

  alias Blitz.{Command, Resources}
  alias Blitz.MixWorkspace.Acquisition
  alias Blitz.TestState.FileFingerprint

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

    validate_keys!(workspace, [:root, :projects, :tasks, :isolation], "workspace")

    %{
      root: workspace |> Map.get(:root, File.cwd!()) |> to_string() |> Path.expand(),
      projects: Enum.map(Map.get(workspace, :projects, ["."]), &to_string/1),
      tasks:
        Map.new(Map.fetch!(workspace, :tasks), fn {name, task} ->
          unless is_atom(name), do: Mix.raise("workspace task names must be atoms")
          {name, normalize_task!(name, task)}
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

  @doc "Build stages for one workspace task and any missing dependency preflight."
  @spec plan(workspace_config(), task_name(), [String.t()]) :: [stage()]
  def plan(config, task, args \\ []) do
    plan_with_budget(config, task, args, [])
  end

  defp plan_with_budget(config, task, args, ceilings) do
    workspace = load!(config)
    task_config = task!(workspace, task)
    commands = Enum.map(paths(workspace), &build_command(workspace, &1, task, task_config, args))
    fetches = if task_config.preflight?, do: preflight(workspace, commands, ceilings), else: []

    [%{task: :deps_get, commands: fetches}, %{task: task, commands: commands}]
    |> Enum.reject(&(&1.commands == []))
  end

  @doc "Run a task in the current Mix workspace."
  def run!(task, args) when is_atom(task), do: run!(load!(), task, args)

  @doc "Run a configured task through the common scheduler."
  def run!(config, task, args), do: run!(config, task, args, [])

  @doc "Run a configured task with the same options as `Blitz.run/2`."
  @spec run!(workspace_config(), task_name(), [String.t()], [Blitz.option()]) :: :ok
  def run!(config, task, args, runner_opts) do
    Blitz.Runner.validate_options!(runner_opts)
    stages = plan_with_budget(config, task, args, Keyword.get(runner_opts, :budget, []))
    Blitz.run!(stages, Keyword.put_new(runner_opts, :fail_fast?, true))
    :ok
  end

  @doc false
  def command(workspace, project, task, args \\ []) do
    workspace = load!(workspace)
    build_command(workspace, project, task, task!(workspace, task), args)
  end

  @doc false
  def placeholder_command(workspace, project, task, args) do
    workspace = load!(workspace)
    config = task!(workspace, task)

    config =
      if is_function(config.env) or is_tuple(config.env), do: %{config | env: nil}, else: config

    build_command(workspace, project, task, config, args)
  end

  @doc false
  def task_config!(workspace, task), do: task!(load!(workspace), task)

  @doc false
  def command_with_overrides(workspace, project, task, args \\ []) do
    workspace = load!(workspace)
    command_details(workspace, project, task, task!(workspace, task), args)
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

    suffix = trim_bytes(slug <> "_", max_bytes - hash_bytes) |> String.trim_trailing("_")

    suffix =
      if suffix == "",
        do: hash,
        else: trim_bytes(suffix, max_bytes - hash_bytes - 1) <> "_" <> hash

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
        wildcard? = String.contains?(spec, ["*", "?", "["])
        matches = if wildcard?, do: Path.wildcard(absolute), else: [absolute]

        if not wildcard? and not File.regular?(Path.join(absolute, "mix.exs")),
          do: Mix.raise("workspace project is missing mix.exs: #{absolute}")

        matches
        |> Enum.filter(&File.regular?(Path.join(&1, "mix.exs")))
        |> Enum.map(&Path.relative_to(&1, workspace.root))
      end)
      |> Enum.uniq()

    _canonical_paths = Enum.reduce(paths, %{}, &register_project_root!(&1, &2, workspace.root))
    paths
  end

  defp register_project_root!(project, seen, root) do
    case FileFingerprint.canonical_root(Path.expand(project, root)) do
      {:ok, canonical} ->
        if previous = seen[canonical] do
          Mix.raise("duplicate workspace directory aliases: #{previous} and #{project}")
        end

        Map.put(seen, canonical, project)

      {:unknown, reason} ->
        Mix.raise("cannot resolve workspace project #{project}: #{inspect(reason)}")
    end
  end

  defp normalize_task!(name, config) do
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
        :cache?,
        :cache_key,
        :read_only?,
        :required_outputs
      ],
      "tasks.#{name}"
    )

    mix_env = Map.get(config, :mix_env, :inherit)
    resources = Map.new(Map.get(config, :resources, %{}))
    Command.demand!("mix", resources)
    key = Map.get(config, :cache_key)

    unless is_nil(key) or (is_binary(key) and byte_size(key) > 0 and String.valid?(key)),
      do: Mix.raise("tasks.#{name}.cache_key must be a nonempty string or nil")

    unless is_list(Map.get(config, :args)),
      do: Mix.raise("tasks.#{name}.args must be a list")

    outputs = required_outputs!(config, name)

    %{
      args: Enum.map(Map.fetch!(config, :args), &to_string/1),
      color: boolean!(config, :color, false),
      env: Map.get(config, :env),
      mix_env: if(mix_env in [nil, :inherit], do: :inherit, else: to_string(mix_env)),
      preflight?: boolean!(config, :preflight?, name != :deps_get),
      resources: resources,
      cache?: boolean!(config, :cache?, true),
      cache_key: key,
      read_only?: boolean!(config, :read_only?, false),
      required_outputs: outputs
    }
  end

  defp required_outputs!(config, name) do
    outputs = Map.get(config, :required_outputs, [])

    unless is_list(outputs) and
             Enum.all?(outputs, fn path ->
               is_binary(path) and path != "" and Path.type(path) == :relative and
                 not Enum.any?(Path.split(path), &(&1 in ["..", ".", ".git", ".blitz"]))
             end),
           do: Mix.raise("tasks.#{name}.required_outputs must be project-relative file paths")

    Enum.sort(Enum.uniq(outputs))
  end

  defp normalize_isolation!(config) do
    config = Map.new(config)
    validate_keys!(config, Map.keys(@default_isolation), "isolation")
    isolation = Map.merge(@default_isolation, config)
    Enum.each([:deps_path, :build_path], &boolean!(isolation, &1, true))

    unless is_nil(isolation.hex_home) or is_binary(isolation.hex_home),
      do: Mix.raise("isolation.hex_home must be a path or nil")

    unless is_list(isolation.unset_env), do: Mix.raise("isolation.unset_env must be a list")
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
    {env, _explicit} = environment_details(workspace, project_path, task, config)
    env
  end

  defp environment_details(workspace, project_path, task, config) do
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

    explicit = callback_env(config.env, context) |> Map.new() |> Enum.sort()

    effective =
      (env ++ Enum.map(isolation.unset_env, &{&1, nil}) ++ explicit) |> Map.new() |> Enum.sort()

    {effective, explicit}
  end

  defp callback_env(nil, _context), do: []
  defp callback_env(env, _context) when is_list(env) or is_map(env), do: normalize_env(env)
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

  defp preflight(workspace, commands, ceilings) do
    capacity = Resources.detect(ceilings)
    memory = Resources.initial_available_mib(capacity)

    if is_integer(memory) and memory >= 384 do
      cpu_slots = max(1, div(capacity.cpu_millicpus, 1000))
      observe_preflight(workspace, commands, min(cpu_slots, div(memory, 384)))
    else
      []
    end
  end

  defp observe_preflight(workspace, commands, concurrency) do
    commands
    |> Task.async_stream(
      fn command -> {command, Acquisition.needed?(workspace, command)} end,
      max_concurrency: concurrency,
      timeout: :infinity
    )
    |> Enum.flat_map(fn
      {:ok, {command, {{:missing, _reasons}, state}}} ->
        [Acquisition.build!(workspace, command, state)]

      {:ok, {_command, {_known_or_unknown, _state}}} ->
        []

      {:exit, reason} ->
        exit(reason)
    end)
  end

  defp build_command(workspace, project, task, config, args) do
    {command, _explicit} = command_details(workspace, project, task, config, args)
    command
  end

  defp command_details(workspace, project, task, config, args) do
    {env, explicit} = environment_details(workspace, project, task, config)

    command =
      Blitz.command(
        id: project,
        command: "mix",
        args: arguments(config, args),
        cd: Path.expand(project, workspace.root),
        env: env,
        resources: config.resources
      )

    {command, explicit}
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
