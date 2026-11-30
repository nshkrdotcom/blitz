defmodule Blitz.MixWorkspace.ImpactPolicy do
  @moduledoc false

  alias Blitz.{Command, MixWorkspace, ProcessExecution}
  alias Blitz.MixWorkspace.Environment
  alias Blitz.TestState.{FileFingerprint, Hash, Observation}

  @builtins %{
    "deps.get" => :deps_get,
    "format" => :format,
    "compile" => :compile,
    "test" => :test,
    "credo" => :credo,
    "dialyzer" => :dialyzer,
    "docs" => :docs
  }
  @outer [
    :dry_run,
    :force,
    :only_projects,
    :changed_files,
    :base,
    :head,
    :store_dir,
    :impact_policy,
    :command_mapper,
    :command_mapper_cache_key,
    :runner_opts,
    :explain
  ]
  @per_task [:force, :only_projects, :command_mapper, :command_mapper_cache_key]

  def options!(opts, scope \\ :outer) do
    unless Keyword.keyword?(opts),
      do: raise(ArgumentError, "impact options must be a keyword list")

    allowed = if scope == :outer, do: @outer, else: @per_task
    opts = Keyword.validate!(opts, allowed)

    validate_scalar_options!(opts)

    validate_mapper!(opts[:command_mapper])

    if Keyword.has_key?(opts, :impact_policy), do: policy!(opts[:impact_policy])

    if Keyword.has_key?(opts, :runner_opts),
      do: Blitz.Runner.validate_options!(opts[:runner_opts])

    opts
  end

  defp validate_mapper!(mapper) when is_nil(mapper) or is_function(mapper, 1), do: :ok

  defp validate_mapper!(_mapper),
    do: raise(ArgumentError, "command_mapper must be a unary function or nil")

  defp validate_scalar_options!(opts) do
    Enum.each([:dry_run, :force, :explain], fn key ->
      if Keyword.has_key?(opts, key) and not is_boolean(opts[key]),
        do: raise(ArgumentError, "#{key} must be boolean")
    end)

    Enum.each([:base, :head, :store_dir, :command_mapper_cache_key], fn key ->
      if Keyword.has_key?(opts, key), do: key!(key, opts[key])
    end)

    Enum.each([:only_projects, :changed_files], fn key ->
      if Keyword.has_key?(opts, key) and
           not (is_list(opts[key]) and Enum.all?(opts[key], &is_binary/1)),
         do: raise(ArgumentError, "#{key} must be a list of paths")
    end)
  end

  def policy!(policy) do
    unless Keyword.keyword?(policy),
      do: raise(ArgumentError, "impact_policy must be a keyword list")

    if Keyword.has_key?(policy, :deps_get_lockfile_self_invalidation) do
      raise ArgumentError,
            "deps_get_lockfile_self_invalidation was removed in 0.6.0; acquisition always includes the lockfile"
    end

    policy =
      Keyword.validate!(policy,
        workspace_invalidators: [],
        aggregate_docs_projects: [],
        extra_config_inputs: %{}
      )

    Enum.each(policy, &validate_policy_input!/1)
    policy
  end

  defp validate_policy_input!({:extra_config_inputs, projects})
       when is_map(projects) and not is_struct(projects) do
    Enum.each(projects, fn {id, paths} ->
      unless is_binary(id) and id != "" and path_list?(paths),
        do: raise(ArgumentError, "extra_config_inputs must map project paths to lists of paths")
    end)
  end

  defp validate_policy_input!({:extra_config_inputs, _value}),
    do: raise(ArgumentError, "extra_config_inputs must map project paths to lists of paths")

  defp validate_policy_input!({key, paths}) do
    unless path_list?(paths),
      do: raise(ArgumentError, "impact_policy #{key} must be a list of paths")
  end

  defp path_list?(paths), do: is_list(paths) and Enum.all?(paths, &is_binary/1)

  defp validate_inspection_projects!(projects, opts) do
    policy = policy!(Keyword.get(opts, :impact_policy, []))

    if is_map(policy[:extra_config_inputs]) do
      unknown =
        Enum.reject(Map.keys(policy[:extra_config_inputs]), fn id ->
          id in projects or Path.type(id) == :absolute
        end)

      if unknown != [],
        do:
          raise(
            ArgumentError,
            "unknown extra_config_inputs projects: #{inspect(Enum.sort(unknown))}"
          )
    end
  end

  def specs!(workspace, specs, opts, projects) when is_list(specs) do
    validate_inspection_projects!(projects, opts)

    Enum.map(specs, fn spec ->
      {task, args, overrides} = normalize_spec!(spec)
      options!(overrides, :task)
      MixWorkspace.task_config!(workspace, task)
      merged = Keyword.merge(opts, overrides)
      selected = selected_projects!(projects, merged[:only_projects])
      {task, args, merged, selected}
    end)
  end

  def specs!(_workspace, _specs, _opts, _projects),
    do: raise(ArgumentError, "task specs must be a list")

  defp normalize_spec!(task) when is_atom(task), do: {task, [], []}
  defp normalize_spec!({task, args}), do: normalize_spec!({task, args, []})

  defp normalize_spec!({task, args, opts})
       when is_atom(task) and is_list(args) and is_list(opts) do
    unless Enum.all?(args, &is_binary/1), do: raise(ArgumentError, "task args must be strings")
    {task, args, opts}
  end

  defp normalize_spec!(spec),
    do: raise(ArgumentError, "invalid task specification: #{inspect(spec)}")

  defp selected_projects!(projects, nil), do: projects

  defp selected_projects!(projects, selected) do
    unknown = selected -- projects
    if unknown != [], do: raise(ArgumentError, "unknown projects: #{Enum.join(unknown, ", ")}")
    Enum.filter(projects, &(&1 in selected))
  end

  def map_command(command, opts) do
    mapped =
      case opts[:command_mapper] do
        nil -> command
        mapper -> mapper.(command) |> Command.new()
      end

    if mapped.id != command.id,
      do: raise(ArgumentError, "command_mapper must preserve project id")

    mapped
  end

  def classify(command, config, state, opts) do
    actual_task = standard_task(command)
    task = inspected_task(actual_task, command.args, state)
    mutable_format? = actual_task == :format and not check_format?(tl(command.args))

    {known_targets?, owned_targets?} =
      if actual_task == :format, do: format_target_scope(command, state, opts), else: {true, true}

    {opaque_env?, opaque_mapper?, consumer_key?} = callback_scope(config, opts)

    read_only? = Map.get(config, :read_only?, false)

    kind =
      task_kind(task, {
        opaque_mapper? and not read_only?,
        mutable_format?,
        owned_targets?,
        read_only?
      })

    reason =
      reuse_restriction(
        kind,
        {config.cache?, opaque_env?, opaque_mapper?, mutable_format?, known_targets?}
      )

    reason = validation_restriction(reason, task, consumer_key?)

    %{
      kind: kind,
      task: task || :custom,
      reusable?: is_nil(reason),
      reason: reason,
      unknown_read_scope?: not owned_targets?
    }
  end

  defp validation_restriction(nil, nil, false),
    do: "custom or aliased task requires a stable validation cache_key"

  defp validation_restriction(reason, _task, _consumer_key?), do: reason

  defp inspected_task(task, [name | _], state) when not is_nil(task) do
    if is_map(state[:inspection]) and is_map(state[:toolchain]) and
         name not in Map.get(state, :aliases, []) and
         name not in Map.get(state, :opaque_tasks, []),
       do: task
  end

  defp inspected_task(_task, _args, _state), do: nil

  defp callback_scope(config, opts) do
    mapper? = not is_nil(opts[:command_mapper])
    mapper_key? = not is_nil(opts[:command_mapper_cache_key])
    env_callback? = is_function(config.env) or is_tuple(config.env)
    task_key? = not is_nil(config.cache_key)

    {env_callback? and not task_key?, mapper? and not mapper_key?,
     task_key? or (mapper? and mapper_key?)}
  end

  defp task_kind(_task, {true, _, _, _}), do: :opaque_writer
  defp task_kind(:format, {false, true, true, _}), do: :writer
  defp task_kind(_task, {false, true, _, _}), do: :opaque_writer
  defp task_kind(:deps_get, _scope), do: :acquisition

  defp task_kind(task, _scope) when task in [:format, :compile, :test, :credo, :dialyzer, :docs],
    do: :validation

  defp task_kind(_task, {false, false, _, true}), do: :validation
  defp task_kind(_task, _scope), do: :opaque_writer

  defp reuse_restriction(_kind, {false, _, _, _, _}), do: "task cache? is false"
  defp reuse_restriction(_kind, {true, true, _, _, _}), do: "task env callback requires cache_key"

  defp reuse_restriction(_kind, {true, false, true, _, _}),
    do: "command_mapper requires command_mapper_cache_key"

  defp reuse_restriction(_kind, {true, false, false, true, _}),
    do: "format may write tracked inputs"

  defp reuse_restriction(_kind, {true, false, false, false, false}),
    do: "formatter targets are outside known owned or explicitly declared inputs"

  defp reuse_restriction(:opaque_writer, _scope),
    do: "custom or aliased task requires an explicit read-only contract and stable validation key"

  defp reuse_restriction(_kind, _scope), do: nil

  def standard_task(%Command{command: executable, args: [task | _]}) do
    if Path.basename(executable) == "mix", do: @builtins[task]
  end

  def standard_task(_), do: nil

  def check_format?(args) do
    {checked?, safe?} =
      Enum.reduce(args, {false, true}, fn arg, {checked, safe} ->
        cond do
          arg in ["--check-formatted", "--check-formatted=true"] ->
            {true, safe}

          arg in ["--check-formatted=false", "--no-check-formatted", "--migrate"] ->
            {false, false}

          String.starts_with?(arg, "--migrate=") ->
            {false, false}

          arg in ["--dry-run", "--no-exit", "--color", "--no-color", "--dot-formatter"] ->
            {checked, safe}

          String.starts_with?(arg, "--dot-formatter=") ->
            {checked, safe}

          String.starts_with?(arg, "-") ->
            {checked, false}

          true ->
            {checked, safe}
        end
      end)

    checked? and safe?
  end

  defp format_target_scope(command, state, opts) do
    root = command.cd || state[:root] || File.cwd!()
    state_root = state[:root] || root

    known =
      state
      |> Map.get(:entries, %{})
      |> Map.keys()
      |> Enum.map(&Path.expand(&1, state_root))
      |> MapSet.new()

    owned =
      state
      |> Map.get(:discovered_paths, MapSet.new())
      |> Enum.map(&Path.expand(&1, state_root))
      |> MapSet.new()

    declared = Keyword.get(opts, :declared_input_paths, []) |> MapSet.new()

    command.args
    |> tl()
    |> format_targets()
    |> Enum.reduce({true, true}, fn target, {all_known, all_owned} ->
      matches = target |> Path.expand(root) |> Path.wildcard(match_dot: true)

      known? =
        paths_in_scope?(matches, &(MapSet.member?(known, &1) or MapSet.member?(declared, &1)))

      owned? =
        paths_in_scope?(matches, fn path ->
          MapSet.member?(owned, path) and
            (path == root or String.starts_with?(path, root <> "/"))
        end)

      {all_known and known?, all_owned and owned?}
    end)
  rescue
    _error -> {false, false}
  end

  defp paths_in_scope?([], _in_scope?), do: false
  defp paths_in_scope?(paths, in_scope?), do: Enum.all?(paths, in_scope?)

  defp format_targets([]), do: []
  defp format_targets(["--dot-formatter", _path | rest]), do: format_targets(rest)
  defp format_targets(["--dot-formatter=" <> _path | rest]), do: format_targets(rest)
  defp format_targets(["-" <> _flag | rest]), do: format_targets(rest)
  defp format_targets([path | rest]), do: [path | format_targets(rest)]

  def workspace_hash(workspace, projects, task, opts, memo) do
    config = Map.fetch!(workspace.tasks, task)

    variant = %{
      task: task,
      policy: policy!(Keyword.get(opts, :impact_policy, [])),
      mapper_cache_key: opts[:command_mapper_cache_key],
      env_callback_code: callback_code(config.env, config.cache_key),
      mapper_code: callback_code(opts[:command_mapper], opts[:command_mapper_cache_key])
    }

    # The memo belongs to one invocation with one discovered project set.
    # Callback code is still read for every decision, not assumed immutable.
    Observation.immutable([memo: memo], {:workspace_identity, variant}, fn ->
      Hash.hash("workspace", Map.merge(variant, workspace_identity(workspace, projects, config)))
    end)
  end

  defp workspace_identity(workspace, projects, config) do
    %{
      root: workspace.root,
      project_paths: projects,
      task_config:
        Map.take(config, [
          :args,
          :color,
          :mix_env,
          :preflight?,
          :cache_key,
          :env_keys,
          :read_only?,
          :required_outputs
        ]),
      isolation: workspace.isolation,
      env_keys: workspace.env_keys,
      runtime: %{elixir: System.version(), otp: System.otp_release(), blitz: blitz_version()}
    }
  end

  def command_identity(command, _state, opts \\ []) do
    env_hash = Hash.hash("selected-env", Environment.selected(command, opts))

    if opts[:unknown_variant?],
      do: {nil, env_hash, nil},
      else: known_command_identity(command, env_hash, opts)
  end

  defp known_command_identity(command, env_hash, opts) do
    executable =
      ProcessExecution.resolve_executable(
        command.command,
        Environment.execution_command(command, opts)
      )

    executable_hash =
      executable &&
        elem(
          Observation.read(opts, {:executable_digest, executable}, fn ->
            executable_digest(executable)
          end),
          0
        )

    canonical = if executable, do: canonical_executable(executable)

    identity =
      if executable_hash && canonical do
        Hash.hash("command", %{
          executable: canonical,
          args: command.args,
          cwd: command.cd && Path.expand(command.cd),
          env_hash: env_hash,
          semantic_keys: opts[:semantic_keys]
        })
      end

    {identity, env_hash, executable_hash}
  end

  defp canonical_executable(path) do
    case FileFingerprint.canonical_path(path) do
      {:ok, canonical} -> canonical
      _ -> nil
    end
  end

  defp executable_digest(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, file} ->
        try do
          digest_chunks(file, :crypto.hash_init(:sha256))
        after
          File.close(file)
        end

      {:error, _reason} ->
        nil
    end
  rescue
    _ -> nil
  end

  defp digest_chunks(file, hash) do
    case IO.binread(file, 65_536) do
      :eof -> hash |> :crypto.hash_final() |> Base.encode16(case: :lower)
      bytes when is_binary(bytes) -> digest_chunks(file, :crypto.hash_update(hash, bytes))
      {:error, _reason} -> nil
    end
  end

  defp callback_code(nil, _key), do: nil
  defp callback_code(_callback, nil), do: nil

  defp callback_code(fun, _key) when is_function(fun) do
    {:module, module} = :erlang.fun_info(fun, :module)
    module_digest(module)
  end

  defp callback_code({module, _function}, _key), do: module_digest(module)
  defp callback_code({module, _function, _args}, _key), do: module_digest(module)
  defp callback_code(_static, _key), do: nil

  defp module_digest(module) do
    if Code.ensure_loaded?(module), do: Base.encode16(module.module_info(:md5), case: :lower)
  end

  defp blitz_version do
    case Application.spec(:blitz, :vsn) do
      nil -> "0.6.0"
      version -> to_string(version)
    end
  end

  defp key!(_key, nil), do: :ok

  defp key!(_key, value) when is_binary(value) and byte_size(value) > 0 do
    unless String.valid?(value), do: raise(ArgumentError, "option must contain valid UTF-8")
  end

  defp key!(key, _value), do: raise(ArgumentError, "#{key} must be a nonempty string or nil")
end
