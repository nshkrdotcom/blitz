defmodule Blitz.MixWorkspace do
  @moduledoc """
  Plan isolated Mix commands for a workspace. Task configuration describes
  resource demand; Blitz owns admission and hardware discovery.
  """

  alias Blitz.Command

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
      [:root, :projects, :tasks, :isolation, :dependencies, :inputs],
      "workspace"
    )

    root = workspace |> Map.get(:root, File.cwd!()) |> to_string() |> Path.expand()

    %{
      root: root,
      dependencies: normalize_dependencies!(Map.get(workspace, :dependencies, %{})),
      inputs: path_list!(Map.get(workspace, :inputs, []), "workspace inputs"),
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

  @doc "Build command stages for a task and its explicitly configured acquisition."
  @spec plan(workspace_config(), task_name(), [String.t()]) :: [stage()]
  def plan(config, task, args \\ []) do
    workspace = load!(config)
    projects = paths(workspace)
    stages(workspace, task, args, projects)
  end

  @doc false
  def stages(workspace, task, args, projects) do
    config = task!(workspace, task)

    acquisition =
      if config.acquire do
        acquire = task!(workspace, config.acquire)

        if acquire.acquire,
          do: Mix.raise("acquisition tasks cannot themselves acquire prerequisites")

        [
          %{
            task: config.acquire,
            commands:
              Enum.map(projects, &build_command(workspace, &1, config.acquire, acquire, []))
          }
        ]
      else
        []
      end

    acquisition ++
      [
        %{
          task: task,
          commands: Enum.map(projects, &build_command(workspace, &1, task, config, args))
        }
      ]
  end

  @doc false
  def task_config(workspace, task), do: task!(workspace, task)

  @doc "Run a task in the current Mix workspace."
  def run!(task, args) when is_atom(task), do: run!(load!(), task, args)

  @doc "Run a configured task through the common scheduler."
  def run!(config, task, args, opts \\ []) do
    config |> plan(task, args) |> Blitz.run!(Keyword.put_new(opts, :fail_fast?, true))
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

    suffix = trim_bytes(slug, max(max_bytes - hash_bytes - 1, 0)) |> String.trim_trailing("_")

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
    workspace.projects
    |> Enum.flat_map(fn spec ->
      absolute = Path.expand(spec, workspace.root)

      matches =
        if String.contains?(spec, ["*", "?", "["]), do: Path.wildcard(absolute), else: [absolute]

      matches
      |> Enum.filter(&File.regular?(Path.join(&1, "mix.exs")))
      |> Enum.map(&Path.relative_to(&1, workspace.root))
    end)
    |> Enum.uniq()
    |> reject_aliases!(workspace.root)
  end

  defp reject_aliases!(paths, root) do
    canonical = Enum.map(paths, &canonical_path(Path.expand(&1, root)))

    unless length(canonical) == length(Enum.uniq(canonical)),
      do: Mix.raise("workspace contains multiple paths to the same physical project")

    paths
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
        :acquire,
        :resources,
        :requires,
        :read_only?,
        :evidence,
        :inputs,
        :required_outputs
      ],
      "tasks.#{name}"
    )

    mix_env = Map.get(config, :mix_env, :inherit)
    evidence = Map.get(config, :evidence)
    read_only? = boolean!(config, :read_only?, not is_nil(evidence))
    acquire = Map.get(config, :acquire)
    args = Enum.map(Map.fetch!(config, :args), &to_string/1)
    if args == [], do: Mix.raise("tasks.#{name} needs Mix task arguments")

    validate_task_contract!(name, evidence, read_only?, acquire)

    resources = Map.new(Map.get(config, :resources, %{}))
    _ = Command.demand!("mix", args, resources)

    %{
      args: args,
      color: boolean!(config, :color, false),
      env: Map.get(config, :env),
      mix_env: if(mix_env in [nil, :inherit], do: :inherit, else: to_string(mix_env)),
      acquire: acquire,
      resources: resources,
      requires: path_list!(Map.get(config, :requires, []), "requires"),
      read_only?: read_only?,
      evidence: evidence,
      inputs: path_list!(Map.get(config, :inputs, []), "task inputs"),
      required_outputs: path_list!(Map.get(config, :required_outputs, []), "required_outputs")
    }
  end

  defp validate_task_contract!(name, evidence, read_only?, acquire) do
    unless is_nil(evidence) or (is_binary(evidence) and evidence != "" and read_only?),
      do: Mix.raise("evidence requires a nonempty semantic key and read_only?: true")

    unless is_nil(acquire) or (is_atom(acquire) and acquire != name),
      do: Mix.raise("acquire must name a different configured task")
  end

  defp normalize_isolation!(config) do
    config = Map.new(config)
    validate_keys!(config, Map.keys(@default_isolation), "isolation")
    isolation = Map.merge(@default_isolation, config)
    Enum.each([:deps_path, :build_path], &boolean!(isolation, &1, true))

    unless is_nil(isolation.hex_home) or
             (is_binary(isolation.hex_home) and isolation.hex_home != ""),
           do: Mix.raise("hex_home must be nil or a nonempty path")

    %{isolation | unset_env: path_list!(isolation.unset_env, "unset_env")}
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

    Command.normalize_env(
      env ++ Enum.map(isolation.unset_env, &{&1, nil}) ++ callback_env(config.env, context)
    )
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

  defp path_list!(paths, label) when is_list(paths) do
    unless Enum.all?(paths, &(is_binary(&1) and &1 != "")),
      do: Mix.raise("#{label} must contain nonempty paths")

    paths
  end

  defp path_list!(_, label), do: Mix.raise("#{label} must be a list of paths")

  defp normalize_dependencies!(dependencies) do
    Map.new(dependencies, fn {path, deps} ->
      unless is_binary(path) and path != "", do: Mix.raise("dependency keys must be paths")
      {path, path_list!(deps, "dependencies for #{path}")}
    end)
  end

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

      {:error, reason} when reason in [:einval, :enoent, :enotdir] ->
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
