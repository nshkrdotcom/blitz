# Project evaluation stays in the disposable companion VM. Project input never
# reaches the caller as executable code or Erlang terms. Only request-local Mix
# application state and explicit child environment are set here.
defmodule Blitz.MixWorkspace.IsolatedInspector do
  @moduledoc false

  alias Mix.Dep
  alias Mix.Dep.{Converger, Loader}
  alias Mix.ProjectStack

  @schema "blitz-mix-inspection-v2-config"
  @limit 8 * 1024 * 1024

  @compiled_runtime %{
    "elixir" => System.version(),
    "otp" => System.otp_release(),
    "erts" => to_string(:erlang.system_info(:version))
  }

  defmacrop fail(reason), do: quote(do: throw({:unknown, unquote(reason)}))

  @doc false
  def compiled_runtime, do: @compiled_runtime

  @doc false
  def main(response, request) do
    Mix.start()
    result = evaluate(Map.put(request, "response_path", response))

    result =
      result
      |> Map.put("request_id", request["request_id"])
      |> Map.put("runtime", compiled_runtime())

    bytes = JSON.encode!(result)

    bytes =
      if byte_size(bytes) <= @limit,
        do: bytes,
        else:
          JSON.encode!(
            Map.put(unknown("response_too_large"), "request_id", request["request_id"])
          )

    File.write!(response, bytes, [:binary, :exclusive])
  end

  @protocol "blitz-inspector-session-1"

  @doc false
  # Development reuse is for projects whose configuration is independent of prior requests.
  def serve(directory) do
    System.argv([])
    Mix.start()
    :ok = Application.stop(:mix)
    # Crypto is inspector-owned: hashing must not change the request baseline.
    {:ok, _} = Application.ensure_all_started(:crypto)
    handshake = Path.join(directory, "handshake.json")

    File.write!(
      handshake <> ".tmp",
      JSON.encode!(%{"protocol" => @protocol, "runtime" => compiled_runtime()}),
      [:exclusive]
    )

    File.rename!(handshake <> ".tmp", handshake)
    loop(directory, 0)
  end

  defp loop(directory, previous_id) do
    path = Path.join(directory, "request.json")

    case File.stat(path) do
      {:error, :enoent} ->
        Process.sleep(5)
        loop(directory, previous_id)

      {:ok, %{type: :regular, size: size}} when size <= @limit ->
        %{
          "protocol" => @protocol,
          "id" => id,
          "root" => root,
          "environment" => env,
          "request" => request
        } = path |> File.read!() |> JSON.decode!()

        true = is_integer(id) and id > previous_id
        true = is_binary(root) and is_map(env) and is_map(request)
        File.rm!(path)
        response = Path.join([directory, Integer.to_string(id), "response.json"])

        result =
          Task.async(fn ->
            evaluate_request(root, env, Map.put(request, "response_path", response))
          end)
          |> Task.await(10_000)
          |> Map.put("request_id", request["request_id"])
          |> Map.put("runtime", compiled_runtime())

        frame = %{"protocol" => @protocol, "id" => id, "response" => result}
        bytes = JSON.encode!(frame)

        bytes =
          if byte_size(bytes) <= @limit,
            do: bytes,
            else: JSON.encode!(%{frame | "response" => unknown("response_too_large")})

        File.write!(response <> ".tmp", bytes, [:binary, :exclusive])
        File.rename!(response <> ".tmp", response)
        loop(directory, id)

      _other ->
        raise "invalid inspector request frame"
    end
  end

  defp evaluate_request(root, env, request) do
    previous_env = System.get_env()

    requested_env =
      Enum.reduce(env, previous_env, fn
        {key, nil}, acc -> Map.delete(acc, key)
        {key, value}, acc -> Map.put(acc, key, value)
      end)

    previous_path = :code.get_path()
    previous_modules = Map.new(:code.all_loaded())
    previous_required = Code.required_files()
    previous_apps = Application.started_applications()
    previous_loaded = Application.loaded_applications()

    try do
      Enum.each(env, &set_environment/1)

      File.cd!(root, fn ->
        Mix.start()
        evaluate(request)
      end)
    after
      # Mix's project/dependency caches can survive application shutdown.
      # Clear them through Mix before releasing the request's modules.
      true = is_nil(Mix.Project.get())
      reset_hex_applications(previous_apps, previous_loaded)
      Mix.State.clear_cache()
      :ok = Application.stop(:mix)
      true = System.get_env() == requested_env
      Enum.each(env, fn {key, _value} -> set_environment({key, previous_env[key]}) end)
      true = :code.set_path(previous_path)
      Code.unrequire_files(Code.required_files() -- previous_required)
      purge_request_modules(previous_modules, previous_path)
      true = Enum.sort(Application.started_applications()) == Enum.sort(previous_apps)
      true = Enum.sort(Application.loaded_applications()) == Enum.sort(previous_loaded)
    end
  end

  # Mix can start the installed Hex archive and its OTP dependencies while
  # converging an ordinary dependency graph. Stop them before purging their
  # code. Do not treat arbitrary project-started applications as reusable.
  defp reset_hex_applications(previous_apps, previous_loaded) do
    started = application_names(Application.started_applications() -- previous_apps) -- [:mix]
    loaded = application_names(Application.loaded_applications() -- previous_loaded) -- [:mix]
    added = Enum.uniq(started ++ loaded)

    if added != [] do
      true = :hex in added
      order = :hex |> application_order() |> Enum.uniq() |> Enum.reverse()
      true = added -- order == []
      Enum.each(order, &release_application(&1, started, loaded))
    end
  end

  defp application_names(applications), do: Enum.map(applications, &elem(&1, 0))

  defp application_order(app) do
    dependencies = Application.spec(app, :applications) || []
    Enum.flat_map(dependencies, &application_order/1) ++ [app]
  end

  defp release_application(app, started, loaded) do
    if app in started, do: :ok = Application.stop(app)
    if app in loaded, do: :ok = Application.unload(app)
  end

  defp set_environment({key, nil}), do: System.delete_env(key)
  defp set_environment({key, value}), do: System.put_env(key, value)

  defp purge_request_modules(previous, paths) do
    Enum.each(:code.all_loaded(), &purge_request_module(&1, previous, paths))
  end

  defp purge_request_module({module, location}, previous, paths) do
    case Map.fetch(previous, module) do
      {:ok, ^location} ->
        :ok

      {:ok, _different} ->
        raise "configuration replaced an existing module"

      :error ->
        unless runtime_module?(location, paths), do: purge_module(module)
    end
  end

  # An empty location denotes code compiled in memory, not a file in the
  # current directory. Relative paths likewise cannot establish VM ownership.
  defp runtime_module?(location, paths) do
    is_list(location) and location != [] and :filename.pathtype(location) == :absolute and
      :filename.dirname(location) in paths
  end

  defp purge_module(module) do
    true = :code.soft_purge(module)
    true = :code.delete(module)
    true = :code.soft_purge(module)
    false = :code.is_loaded(module)
  end

  defp evaluate(request) do
    true = request["schema"] == @schema
    System.argv([])
    set_context(request)

    Mix.Project.in_project(:blitz_isolated_inspector, File.cwd!(), [], fn _module ->
      {data, lock} = project(Mix.Project.config(), request)
      materialization = materialization(data["declarations"], lock, data["paths"], request)
      Map.put(data, "materialization", materialization)
    end)
  rescue
    error -> unknown("inspection_failed:" <> Atom.to_string(error.__struct__))
  catch
    :throw, {:unknown, reason} -> unknown(reason)
    _kind, _reason -> unknown("inspection_failed")
  end

  defp set_context(request) do
    if env = request["mix_env"], do: Mix.env(String.to_atom(env))
    Mix.target(String.to_atom(request["mix_target"] || "host"))
  end

  defp project(config, request) do
    ensure_version(config)
    ensure_cli_context(request)
    root = File.cwd!()
    lockfile = path(Keyword.get(config, :lockfile, "mix.lock"), root)
    {own_lock, lock_state} = read_lock(lockfile)
    resolution_lockfile = request["resolution_lockfile"] || lockfile

    {lock, resolution_lock} =
      if resolution_lockfile == lockfile,
        do: {own_lock, lock_state},
        else: read_lock(resolution_lockfile)

    declarations = declarations(Keyword.get(config, :deps, []), root, lock)
    aliases = aliases(Keyword.get(config, :aliases, []))
    {semantic_config, opaque_tasks} = semantic_config(config)
    {paths, input_opaque} = observed_paths(config, root, lockfile, request["args"])
    opaque_tasks = Enum.uniq(opaque_tasks ++ input_opaque)

    data = %{
      "schema" => @schema,
      "status" => "ok",
      "context" => %{"env" => Atom.to_string(Mix.env()), "target" => Atom.to_string(Mix.target())},
      "toolchain" => %{
        "elixir" => System.version(),
        "otp" => to_string(:erlang.system_info(:otp_release)),
        "erts" => to_string(:erlang.system_info(:version))
      },
      "paths" => paths,
      "declarations" => declarations,
      "lock" => lock_state,
      "resolution_lockfile" => resolution_lockfile,
      "resolution_lock" => resolution_lock,
      "aliases" => aliases,
      "opaque_tasks" => opaque_tasks,
      "semantic_config" => semantic_config
    }

    {data, lock}
  end

  defp observed_paths(config, root, lockfile, args) do
    paths = paths(config, root, lockfile)
    {format_patterns, formatter_configs, format_opaque} = formatter_inputs(root, paths, args)
    {credo_patterns, credo_opaque} = credo_inputs(root, paths)

    paths =
      paths
      |> Map.put("format_patterns", format_patterns)
      |> Map.put("credo_patterns", credo_patterns)
      |> Map.update!("config", &Enum.uniq(&1 ++ formatter_configs))

    {paths, format_opaque ++ credo_opaque}
  end

  defp ensure_cli_context(request) do
    module = Mix.Project.get!()

    if is_nil(request["mix_target"]) and function_exported?(module, :cli, 0) do
      configuration = module.cli()
      unless Keyword.keyword?(configuration), do: fail("unsupported_cli_configuration")

      if Keyword.has_key?(configuration, :default_target) or
           Keyword.has_key?(configuration, :preferred_targets),
         do: fail("unresolved_project_cli_target")
    end
  end

  defp ensure_version(config) do
    case Keyword.get(config, :elixir) do
      nil ->
        :ok

      requirement when is_binary(requirement) ->
        unless Version.match?(System.version(), requirement),
          do: fail("incompatible_elixir_version")

      _other ->
        fail("unsupported_elixir_requirement")
    end
  end

  defp read_lock(lockfile) do
    case File.stat(lockfile) do
      {:error, :enoent} ->
        {%{}, %{"status" => "missing", "digest" => nil, "entries" => %{}}}

      {:ok, %{type: :regular, size: size}} when size <= @limit ->
        bytes = File.read!(lockfile)

        lock = parse_lock(bytes, lockfile)

        {lock,
         %{
           "status" => "ok",
           "digest" => digest(bytes),
           "entries" => Map.new(lock, fn {key, value} -> {key, typed(value)} end)
         }}

      {:ok, _stat} ->
        fail("unsupported_lock_file")

      {:error, _reason} ->
        fail("unreadable_lock")
    end
  end

  defp parse_lock(bytes, lockfile) do
    case Code.string_to_quoted(bytes, file: lockfile, emit_warnings: false) do
      {:ok, ast} -> normalize_lock(literal(ast))
      _error -> fail("malformed_lock")
    end
  end

  defp normalize_lock(value) when is_map(value) do
    Enum.reduce(value, %{}, fn {key, entry}, acc ->
      key = lock_key(key)
      if Map.has_key?(acc, key), do: fail("ambiguous_lock_key")
      validate_lock_entry(entry)
      Map.put(acc, key, entry)
    end)
  end

  defp normalize_lock(_value), do: fail("lock_not_map")

  # Extract literal AST rather than evaluating it. Calls, aliases, interpolated
  # binaries, structs, comprehensions and map updates cannot reach a value.
  defp literal({:%{}, _metadata, entries}) when is_list(entries) do
    Enum.reduce(entries, %{}, fn
      {key, value}, acc ->
        key = literal(key)
        if Map.has_key?(acc, key), do: fail("duplicate_literal_key")
        Map.put(acc, key, literal(value))

      _other, _acc ->
        fail("nonliteral_lock")
    end)
  end

  defp literal({:{}, _metadata, values}) when is_list(values),
    do: values |> Enum.map(&literal/1) |> List.to_tuple()

  defp literal({left, right}), do: {literal(left), literal(right)}
  defp literal({:-, _metadata, [value]}) when is_integer(value) or is_float(value), do: -value
  defp literal({:+, _metadata, [value]}) when is_integer(value) or is_float(value), do: value
  defp literal(value) when is_list(value), do: Enum.map(value, &literal/1)

  defp literal(value)
       when is_atom(value) or is_binary(value) or is_number(value) do
    value
  end

  defp literal(_value), do: fail("nonliteral_lock")

  defp lock_key(key) when is_atom(key), do: Atom.to_string(key)
  defp lock_key(key) when is_binary(key) and byte_size(key) > 0, do: key
  defp lock_key(_key), do: fail("invalid_lock_key")

  defp validate_lock_entry({:git, url, revision, options})
       when is_binary(url) and is_binary(revision) and is_list(options) do
    unless Keyword.keyword?(options) and revision != "", do: fail("invalid_git_lock")
    typed(options)
    :ok
  end

  defp validate_lock_entry(entry) when is_tuple(entry) and tuple_size(entry) in [7, 8],
    do: validate_hex_entry(Tuple.to_list(entry), entry)

  defp validate_lock_entry(_entry), do: fail("unexpected_lock_entry")

  defp validate_hex_entry(
         [:hex, package, version, checksum, managers, deps, repository | rest],
         entry
       )
       when (is_atom(package) or is_binary(package)) and is_binary(version) and
              (is_binary(checksum) or is_nil(checksum)) and is_list(managers) and
              is_list(deps) and is_binary(repository) do
    validate_hex_fields!(managers, deps, rest)
    typed(entry)
    :ok
  end

  defp validate_hex_entry(_values, _entry), do: fail("invalid_hex_lock")

  defp validate_hex_fields!(managers, deps, rest) do
    unless Enum.all?(managers, &is_atom/1), do: fail("invalid_hex_lock")
    unless Enum.all?(rest, &(is_nil(&1) or is_binary(&1))), do: fail("invalid_hex_lock")
    Enum.each(deps, &normalize_dep/1)
  end

  defp declarations(deps, root, lock) when is_list(deps) do
    Enum.map(deps, fn dep ->
      {app, requirement, options} = normalize_dep(dep)
      app_name = Atom.to_string(app)
      declared = path_option(app_name, options, root)

      kind =
        cond do
          declared -> "path"
          Keyword.has_key?(options, :git) or Keyword.has_key?(options, :github) -> "git"
          true -> "hex"
        end

      %{
        "app" => app_name,
        "requirement" => typed(requirement),
        "options" =>
          Enum.map(options, fn {key, value} ->
            %{"key" => Atom.to_string(key), "value" => typed(value)}
          end),
        "kind" => kind,
        "path" => declared,
        "env" => dependency_env(options),
        "system_env" => system_env(Keyword.get(options, :system_env, [])),
        "only" => restriction(Keyword.get(options, :only)),
        "targets" => restriction(Keyword.get(options, :targets)),
        "optional" => boolean_option(options, :optional),
        "override" => boolean_option(options, :override),
        "lock" => if(Map.has_key?(lock, app_name), do: typed(lock[app_name]), else: nil)
      }
    end)
  end

  defp declarations(_deps, _root, _lock), do: fail("unsupported_dependency_declarations")

  defp normalize_dep({app, options}) when is_atom(app) and is_list(options),
    do: normalize_dep({app, nil, options})

  defp normalize_dep({app, requirement}) when is_atom(app),
    do: normalize_dep({app, requirement, []})

  defp normalize_dep({app, requirement, options}) when is_atom(app) and is_list(options) do
    unless Keyword.keyword?(options), do: fail("invalid_dependency_options")
    typed(requirement)
    Enum.each(options, fn {_key, value} -> typed(value) end)
    {app, requirement, options}
  end

  defp normalize_dep(_dep), do: fail("unsupported_dependency_declaration")

  defp path_option(app, options, root) do
    cond do
      value = Keyword.get(options, :path) -> path(value, root)
      Keyword.get(options, :in_umbrella, false) == true -> Path.expand("../" <> app, root)
      true -> nil
    end
  end

  defp dependency_env(options) do
    default = if Keyword.get(options, :in_umbrella, false), do: Mix.env(), else: :prod

    case Keyword.get(options, :env, default) do
      env when is_atom(env) -> Atom.to_string(env)
      _other -> fail("unsupported_dependency_environment")
    end
  end

  defp system_env(env) when is_list(env) or is_map(env) do
    Enum.map(env, fn
      {key, value} when is_binary(key) and is_binary(value) -> [key, value]
      _other -> fail("unsupported_dependency_system_env")
    end)
  end

  defp system_env(_env), do: fail("unsupported_dependency_system_env")
  defp restriction(nil), do: nil
  defp restriction(value) when is_atom(value), do: [Atom.to_string(value)]

  defp restriction(values) when is_list(values) do
    if Enum.all?(values, &is_atom/1),
      do: Enum.map(values, &Atom.to_string/1),
      else: fail("unsupported_dependency_restriction")
  end

  defp restriction(_value), do: fail("unsupported_dependency_restriction")

  defp boolean_option(options, key) do
    case Keyword.get(options, key, false) do
      value when is_boolean(value) -> value
      _other -> fail("unsupported_dependency_boolean")
    end
  end

  defp aliases(values) when is_list(values) do
    unless Keyword.keyword?(values), do: fail("unsupported_alias_configuration")
    values |> Keyword.keys() |> Enum.map(&Atom.to_string/1) |> Enum.uniq() |> Enum.sort()
  end

  defp aliases(_values), do: fail("unsupported_alias_configuration")

  defp semantic_config(config) do
    common = [
      :app,
      :version,
      :elixir,
      :language,
      :compilers,
      :elixirc_paths,
      :erlc_paths,
      :elixirc_options,
      :erlc_options,
      :test_paths,
      :test_pattern,
      :test_ignore_filters,
      :config_path,
      :lockfile,
      :deps_path,
      :build_path,
      :build_per_environment,
      :consolidate_protocols,
      :preferred_cli_env,
      :start_permanent
    ]

    normalized = config |> Keyword.take(common) |> typed()

    Enum.reduce(
      [{:docs, ["docs"]}, {:dialyzer, ["dialyzer"]}, {:test_coverage, ["test"]}],
      {%{"common" => normalized}, []},
      fn {key, affected}, {acc, opaque} ->
        try do
          {Map.put(acc, Atom.to_string(key), typed(Keyword.get(config, key))), opaque}
        catch
          :throw, {:unknown, _reason} -> {acc, affected ++ opaque}
        end
      end
    )
  end

  defp paths(config, root, lockfile) do
    docs = Keyword.get(config, :docs, [])
    docs_options = if is_list(docs) and Keyword.keyword?(docs), do: docs, else: []
    extras = Keyword.get(docs_options, :extras, [])
    extras = if is_list(extras), do: Enum.map(extras, &extra_path/1), else: []
    config_path = path(Keyword.get(config, :config_path, "config/config.exs"), root)
    config_directory = Path.dirname(config_path)

    config_inputs =
      if config_directory == root do
        [
          config_path,
          Path.join(root, Atom.to_string(Mix.env()) <> ".exs"),
          Path.join(root, "runtime.exs")
        ]
      else
        [config_path, config_directory]
      end

    source =
      path_list(Keyword.get(config, :elixirc_paths, ["lib"]), root) ++
        path_list(Keyword.get(config, :erlc_paths, ["src"]), root) ++ [Path.join(root, "priv")]

    %{
      "root" => root,
      "mix" => path(Mix.Project.project_file() || "mix.exs", root),
      "lock" => lockfile,
      "deps" => Mix.Project.deps_path(config),
      "build" => Mix.Project.build_path(config),
      "source" => Enum.uniq(source),
      "test" => path_list(Keyword.get(config, :test_paths, ["test"]), root),
      "config" => config_inputs,
      "docs" => Enum.map(["docs", "guides" | Enum.reject(extras, &is_nil/1)], &path(&1, root)),
      "docs_inputs" => Enum.map(Enum.reject(extras, &is_nil/1), &path(&1, root)),
      "outputs" => [
        Mix.Project.deps_path(config),
        Mix.Project.build_path(config),
        path(Keyword.get(docs_options, :output, "doc"), root)
      ]
    }
  end

  defp extra_path({file, _options}) when is_binary(file) or is_atom(file), do: to_string(file)
  defp extra_path(file) when is_binary(file), do: file
  defp extra_path(_value), do: nil
  defp path(value, root) when is_binary(value), do: Path.expand(value, root)
  defp path(_value, _root), do: fail("unsupported_configured_path")
  defp path_list(values, root) when is_list(values), do: Enum.map(values, &path(&1, root))
  defp path_list(_values, _root), do: fail("unsupported_configured_paths")

  # Formatter/Credo configuration is never evaluated. Supported literal input
  # selections become explicit patterns, expanded afresh by each file snapshot
  # even when the project observation itself is memoized. This catches newly
  # created ignored inputs. External/nested ownership or executable config is an
  # opaque task contract, rather than a partial standard-task fingerprint.
  defp formatter_inputs(root, paths, args) do
    filename = formatter_filename(args, ".formatter.exs") |> path(root)

    try do
      {patterns, configs, _seen} = formatter_file(filename, root, paths, MapSet.new())
      {Enum.uniq(patterns), Enum.uniq(configs), []}
    rescue
      _error -> {[], [filename], ["format"]}
    catch
      :throw, {:unknown, _reason} -> {[], [filename], ["format"]}
    end
  end

  defp formatter_filename([], filename), do: filename

  defp formatter_filename(["--dot-formatter", value | rest], _filename),
    do: formatter_filename(rest, value)

  defp formatter_filename(["--dot-formatter=" <> value | rest], _filename),
    do: formatter_filename(rest, value)

  defp formatter_filename([_arg | rest], filename), do: formatter_filename(rest, filename)

  defp formatter_file(filename, root, paths, seen) do
    if MapSet.member?(seen, filename), do: fail("recursive_formatter_configuration")
    unless owned_selection?(filename, root, paths), do: fail("external_formatter_configuration")
    seen = MapSet.put(seen, filename)

    case configuration_file(filename) do
      :missing ->
        {[], [filename], seen}

      options when is_list(options) ->
        unless Keyword.keyword?(options), do: fail("unsupported_formatter_configuration")
        directory = Path.dirname(filename)
        inputs = selection_patterns(Keyword.get(options, :inputs, []), directory, root, paths)

        subdirectories =
          selection_patterns(Keyword.get(options, :subdirectories, []), directory, root, paths)

        child_configs = Enum.map(subdirectories, &Path.join(&1, ".formatter.exs"))

        Enum.reduce(child_configs, {inputs ++ child_configs, [filename], seen}, fn pattern, acc ->
          formatter_children(pattern, acc, root, paths)
        end)

      _other ->
        fail("unsupported_formatter_configuration")
    end
  end

  defp formatter_children(pattern, acc, root, paths) do
    Enum.reduce(Path.wildcard(pattern, match_dot: true), acc, fn child,
                                                                 {patterns, configs, seen} ->
      {next_patterns, next_configs, seen} = formatter_file(child, root, paths, seen)
      {patterns ++ next_patterns, configs ++ next_configs, seen}
    end)
  end

  defp credo_inputs(root, paths) do
    case configuration_file(Path.join(root, ".credo.exs")) do
      :missing ->
        {[], []}

      %{configs: configurations} = configuration_root when is_list(configurations) ->
        required =
          selection_patterns(Map.get(configuration_root, :requires, []), root, root, paths)

        patterns = Enum.flat_map(configurations, &credo_configuration_patterns(&1, root, paths))

        {Enum.uniq(required ++ patterns), []}

      _other ->
        fail("unsupported_credo_configuration")
    end
  rescue
    _error -> {[], ["credo"]}
  catch
    :throw, {:unknown, _reason} -> {[], ["credo"]}
  end

  defp credo_configuration_patterns(configuration, root, paths) when is_map(configuration) do
    files = Map.get(configuration, :files, %{})
    unless is_map(files), do: fail("unsupported_credo_inputs")

    included =
      files
      |> Map.get(:included, ["lib/", "src/", "test/"])
      |> Enum.map(&credo_input_pattern(&1, root))

    selection_patterns(included, root, root, paths) ++
      selection_patterns(Map.get(configuration, :requires, []), root, root, paths)
  end

  defp credo_configuration_patterns(_configuration, _root, _paths),
    do: fail("unsupported_credo_configuration")

  defp credo_input_pattern(value, root) when is_binary(value) do
    if String.ends_with?(value, "/") or File.dir?(Path.expand(value, root)),
      do: Path.join(value, "**/*"),
      else: value
  end

  defp credo_input_pattern(value, _root), do: value

  defp configuration_file(filename) do
    case File.stat(filename) do
      {:error, :enoent} ->
        :missing

      {:ok, %{type: :regular, size: size}} when size <= @limit ->
        case Code.string_to_quoted(File.read!(filename), file: filename) do
          {:ok, ast} -> configuration_literal(ast)
          _other -> fail("malformed_task_configuration")
        end

      _other ->
        fail("unreadable_task_configuration")
    end
  end

  defp configuration_literal({:%{}, _metadata, entries}) when is_list(entries) do
    Enum.reduce(entries, %{}, fn
      {key, value}, acc ->
        key = configuration_literal(key)
        if Map.has_key?(acc, key), do: fail("duplicate_configuration_key")
        Map.put(acc, key, configuration_literal(value))

      _other, _acc ->
        fail("dynamic_task_configuration")
    end)
  end

  defp configuration_literal({:__aliases__, _metadata, components}) when is_list(components) do
    if Enum.all?(components, &is_atom/1),
      do: {"static_module", Enum.map(components, &Atom.to_string/1)},
      else: fail("dynamic_task_configuration")
  end

  defp configuration_literal({:sigil_r, _metadata, [{:<<>>, _parts, [source]}, modifiers]})
       when is_binary(source) and is_list(modifiers),
       do: {"static_regex", source, List.to_string(modifiers)}

  defp configuration_literal({:{}, _metadata, values}) when is_list(values),
    do: values |> Enum.map(&configuration_literal/1) |> List.to_tuple()

  defp configuration_literal({left, right}),
    do: {configuration_literal(left), configuration_literal(right)}

  defp configuration_literal({:-, _metadata, [value]}) when is_integer(value) or is_float(value),
    do: -value

  defp configuration_literal({:+, _metadata, [value]}) when is_integer(value) or is_float(value),
    do: value

  defp configuration_literal(value) when is_list(value),
    do: Enum.map(value, &configuration_literal/1)

  defp configuration_literal(value)
       when is_atom(value) or is_binary(value) or is_number(value) do
    value
  end

  defp configuration_literal(_value), do: fail("dynamic_task_configuration")

  defp selection_patterns(values, directory, root, paths) when is_list(values) do
    Enum.map(values, fn pattern ->
      unless is_binary(pattern) and pattern != "" and not String.contains?(pattern, ".."),
        do: fail("unsupported_task_input_pattern")

      absolute = Path.expand(pattern, directory)

      prefix =
        absolute
        |> Path.split()
        |> Enum.take_while(&(not String.contains?(&1, ["*", "?", "{", "["])))
        |> Path.join()

      unless owned_selection?(prefix, root, paths), do: fail("external_task_input_pattern")

      ensure_selected_paths!(absolute, root, paths)

      absolute
    end)
  end

  defp selection_patterns(_values, _directory, _root, _paths),
    do: fail("unsupported_task_input_patterns")

  defp ensure_selected_paths!(pattern, root, paths) do
    Enum.each(Path.wildcard(pattern, match_dot: true), fn selected ->
      unless owned_selection?(selected, root, paths), do: fail("external_task_input_pattern")
    end)
  end

  defp owned_selection?(selected, root, paths) do
    within?(selected, root) and
      not Enum.any?(paths["outputs"], &within?(selected, &1)) and
      not Enum.any?(
        Path.split(Path.relative_to(selected, root)),
        &(&1 in [".git", ".blitz", "_build", "deps", "doc"])
      ) and
      owned_ancestors?(selected, root)
  end

  defp owned_ancestors?(root, root), do: true

  defp owned_ancestors?(selected, root) do
    case File.lstat(selected) do
      {:ok, %{type: :symlink}} ->
        false

      {:ok, %{type: :directory}} ->
        not File.exists?(Path.join(selected, "mix.exs")) and
          owned_ancestors?(Path.dirname(selected), root)

      {:ok, _stat} ->
        owned_ancestors?(Path.dirname(selected), root)

      {:error, :enoent} ->
        owned_ancestors?(Path.dirname(selected), root)

      _other ->
        false
    end
  end

  defp within?(selected, root), do: selected == root or String.starts_with?(selected, root <> "/")

  defp materialization(declarations, lock, paths, request) do
    env = if request["acquisition"], do: request["only"], else: Atom.to_string(Mix.env())
    target = Atom.to_string(Mix.target())
    applicable = Enum.filter(declarations, &applicable?(&1, env, target))

    {required, path_dependencies, path_projects} =
      resolved_materialization(applicable, lock, paths, env, target, request)

    %{
      "status" => "ok",
      "required" => required,
      "path_dependencies" => path_dependencies,
      "path_projects" => path_projects,
      "env" => env,
      "target" => target
    }
  rescue
    _error -> %{"status" => "unknown", "reason" => "dependency_resolution_failed"}
  catch
    :throw, {:unknown, reason} -> %{"status" => "unknown", "reason" => reason}
  end

  defp resolved_materialization([], _lock, _paths, _env, _target, _request),
    do: {[], [], %{"status" => "ok", "projects" => []}}

  defp resolved_materialization(applicable, lock, paths, env, target, request) do
    # Mix supplies the actual applicable dependency graph when its checkouts are
    # available. The literal Hex closure below also retains missing fetchable
    # nodes; unrelated lock keys never enter the required set.
    {loaded, path_projects} = load_dependencies(env, target, lock, request)
    loaded_by_app = Map.new(loaded, &{Atom.to_string(Map.fetch!(&1, :app)), &1})
    roots = Map.new(applicable, &{&1["app"], &1})

    resolution = %{roots: roots, loaded: loaded_by_app, lock: lock, paths: paths, target: target}
    {required, _seen} = collect_required(applicable, resolution, env, %{}, %{})

    required =
      loaded
      |> Enum.reduce(required, &include_resolved(&1, &2, lock))
      |> Map.values()
      |> Enum.sort_by(& &1["app"])

    path_dependencies =
      loaded
      |> Enum.filter(&(&1.scm == Mix.SCM.Path))
      |> Enum.map(&resolved_path_declaration(&1, paths["root"], lock))

    {required, path_dependencies, path_projects}
  end

  defp include_resolved(dependency, required, lock) do
    validate_resolved(dependency)
    app = Atom.to_string(dependency.app)
    kind = if dependency.scm == Mix.SCM.Path, do: "path", else: "remote"

    Map.put(required, app, %{
      "app" => app,
      "kind" => kind,
      "path" => Path.expand(Keyword.fetch!(dependency.opts, :dest)),
      "locked" => kind == "path" or Map.has_key?(lock, app)
    })
  end

  defp resolved_path_declaration(dependency, root, lock) do
    options =
      dependency.opts
      |> Keyword.drop([:build, :dest, :lock, :checkout, :app_properties])
      |> Keyword.put(:path, Keyword.fetch!(dependency.opts, :dest))

    options =
      if dependency.system_env == [],
        do: options,
        else: Keyword.put(options, :system_env, dependency.system_env)

    declarations([{dependency.app, dependency.requirement, options}], root, lock) |> hd()
  end

  defp load_dependencies(env, target, lock, request) do
    opts = [env: if(env, do: String.to_atom(env), else: nil), target: String.to_atom(target)]

    # Mix's own loader may evaluate its lockfile. Supply a new file containing
    # only our validated literal values, outside all observed project roots.
    # No executable expression from the original lockfile can reach that API.
    safe_lock = Path.join(Path.dirname(request["response_path"]), "validated.lock")
    atom_lock = Map.new(lock, fn {name, entry} -> {String.to_atom(name), entry} end)
    File.write!(safe_lock, atom_lock |> Macro.escape() |> Macro.to_string(), [:exclusive])

    # Keep the already evaluated consumer on the project stack. Re-entering
    # the project would execute project/0 again and resolve a different config
    # from the one used to construct the observation above. Only override the
    # current stack entry's lockfile, after recording the original lock metadata.
    ProjectStack.merge_config(lockfile: safe_lock)

    unless Mix.Project.config()[:lockfile] == safe_lock,
      do: fail("safe_resolution_lock_unavailable")

    converge_with_projects(opts, lock, request)
  end

  defp converge_with_projects(opts, lock, request) do
    {loaded, before, _lock} =
      Converger.converge(%{}, nil, opts, fn dependency, observed, current_lock ->
        observed = remember_path_project(dependency, observed, lock, request)
        {dependency, observed, current_lock}
      end)

    {loaded, resolved_path_projects(loaded, before, lock, request)}
  end

  defp remember_path_project(%Dep{scm: Mix.SCM.Path} = dependency, observed, lock, request) do
    Map.put(observed, dependency.app, path_project(dependency, lock, request))
  end

  defp remember_path_project(_dependency, observed, _lock, _request), do: observed

  defp resolved_path_projects(loaded, before, lock, request) do
    projects =
      for %Dep{scm: Mix.SCM.Path} = dependency <- loaded do
        unless Dep.mix?(dependency), do: fail("unsupported_path_project_manager")

        case {Map.get(before, dependency.app), path_project(dependency, lock, request)} do
          {{:ok, project}, {:ok, project}} ->
            Map.put(project, "direct", dependency.top_level)

          {{:unknown, reason}, _after} ->
            fail(reason)

          {_before, {:unknown, reason}} ->
            fail(reason)

          _other ->
            fail("unstable_or_unavailable_path_project")
        end
      end

    %{"status" => "ok", "projects" => Enum.sort_by(projects, & &1["app"])}
  catch
    :throw, {:unknown, reason} -> %{"status" => "unknown", "reason" => reason}
  end

  defp path_project(dependency, lock, request) do
    root = Keyword.fetch!(dependency.opts, :dest)
    mixfile = Path.join(root, "mix.exs")
    before = project_digest(mixfile)

    # Mix changes Mix.env independently of the process's MIX_ENV. Retain the
    # canonical configuration argv and scope system_env as Mix's loader does.
    project =
      Loader.with_system_env(dependency, fn ->
        read_path_project(dependency, root, lock, request)
      end)

    unless before == project_digest(mixfile), do: fail("path_project_mutated_mixfile")
    {:ok, Map.put(project, "mix_digest", before)}
  rescue
    _error -> {:unknown, "path_project_inspection_failed"}
  catch
    :throw, {:unknown, reason} -> {:unknown, reason}
  end

  defp project_digest(mixfile) do
    case File.stat(mixfile) do
      {:ok, %{type: :regular, size: size}} when size <= @limit -> digest(File.read!(mixfile))
      _other -> fail("unsupported_path_project_file")
    end
  end

  defp read_path_project(dependency, root, lock, request) do
    previous_env = Mix.env()

    try do
      Mix.env(Keyword.get(dependency.opts, :env) || :prod)

      # Read the project's own lock and input paths before inherited overrides.
      # The resolved declaration and consumer config bind the actual overrides.
      Mix.Project.in_project(dependency.app, root, [], fn _module ->
        path_project_data(dependency, Mix.Project.config(), lock, request)
      end)
    after
      Mix.env(previous_env)
    end
  end

  defp path_project_data(dependency, config, lock, request) do
    ensure_version(config)
    root = File.cwd!()
    lockfile = path(Keyword.get(config, :lockfile, "mix.lock"), root)
    {_own_lock, lock_state} = read_lock(lockfile)
    {semantic_config, _opaque_tasks} = semantic_config(config)
    {paths, _opaque} = observed_paths(config, root, lockfile, request["args"])

    %{
      "app" => Atom.to_string(dependency.app),
      "context" => %{"env" => Atom.to_string(Mix.env()), "target" => Atom.to_string(Mix.target())},
      "paths" => paths,
      "lock" => lock_state,
      "declarations" => declarations(Keyword.get(config, :deps, []), root, lock),
      "semantic_config" => %{"common" => semantic_config["common"]}
    }
  end

  defp collect_required([], _resolution, _env, required, seen), do: {required, seen}

  defp collect_required([declaration | rest], resolution, env, required, seen) do
    app = declaration["app"]
    declaration = select_declaration(declaration, resolution.roots[app])

    {required, seen} =
      if Map.has_key?(seen, app) or optional_unselected?(declaration, resolution) or
           not applicable?(declaration, env, resolution.target) do
        {required, seen}
      else
        collect_dependency(declaration, resolution, required, seen)
      end

    collect_required(rest, resolution, env, required, seen)
  end

  defp select_declaration(_declaration, %{"override" => true} = root), do: root
  defp select_declaration(declaration, _root), do: declaration

  defp optional_unselected?(%{"optional" => true, "app" => app}, resolution) do
    not Map.has_key?(resolution.roots, app) and not Map.has_key?(resolution.loaded, app)
  end

  defp optional_unselected?(_declaration, _resolution), do: false

  defp collect_dependency(declaration, resolution, required, seen) do
    app = declaration["app"]
    dependency = resolution.loaded[app]
    validate_resolved(dependency)
    destination = dependency_path(dependency, declaration, resolution.paths)
    kind = if declaration["kind"] == "path", do: "path", else: "remote"
    locked = kind == "path" or Map.has_key?(resolution.lock, app)

    required =
      Map.put(required, app, %{
        "app" => app,
        "kind" => kind,
        "path" => destination,
        "locked" => locked
      })

    children = dependency_children(dependency, declaration, resolution.lock, destination)
    collect_required(children, resolution, declaration["env"], required, Map.put(seen, app, true))
  end

  defp applicable?(declaration, env, target) do
    (is_nil(env) or is_nil(declaration["only"]) or env in declaration["only"]) and
      (is_nil(declaration["targets"]) or target in declaration["targets"])
  end

  defp validate_resolved(nil), do: :ok

  defp validate_resolved(dependency) do
    case Map.get(dependency, :status) do
      {kind, _detail}
      when kind in [:diverged, :divergedreq, :divergedonly, :divergedtargets, :overridden] ->
        fail("ambiguous_dependency_resolution")

      {:divergedreq, _left, _right} ->
        fail("ambiguous_dependency_resolution")

      _other ->
        :ok
    end
  end

  defp dependency_path(nil, %{"kind" => "path", "path" => path}, _paths), do: path
  defp dependency_path(nil, declaration, paths), do: Path.join(paths["deps"], declaration["app"])

  defp dependency_path(dependency, declaration, paths) do
    case Keyword.get(Map.get(dependency, :opts, []), :dest) do
      value when is_binary(value) -> Path.expand(value, paths["root"])
      _other -> dependency_path(nil, declaration, paths)
    end
  end

  defp dependency_children(dependency, %{"kind" => "hex"} = declaration, lock, destination) do
    case lock[declaration["app"]] do
      entry when is_tuple(entry) and tuple_size(entry) in [7, 8] and elem(entry, 0) == :hex ->
        declarations(elem(entry, 5), destination, lock)

      _other ->
        loaded_children(dependency, declaration, lock, destination)
    end
  end

  defp dependency_children(dependency, declaration, lock, destination),
    do: loaded_children(dependency, declaration, lock, destination)

  defp loaded_children(nil, %{"kind" => "hex"}, _lock, _destination),
    do: fail("unresolved_remote_dependencies")

  defp loaded_children(nil, _declaration, _lock, _destination),
    do: fail("unavailable_dependency_graph")

  defp loaded_children(dependency, _declaration, lock, destination) do
    if not File.dir?(destination), do: fail("unavailable_dependency_graph")

    Enum.map(Map.get(dependency, :deps, []), fn child ->
      opts = Map.get(child, :opts, [])
      raw = {Map.fetch!(child, :app), Map.get(child, :requirement), opts}
      declarations([raw], destination, lock) |> hd()
    end)
  end

  defp typed(nil), do: nil

  defp typed(value)
       when is_boolean(value) or is_binary(value) or is_integer(value) or is_float(value),
       do: value

  defp typed(value) when is_atom(value), do: %{"type" => "atom", "value" => Atom.to_string(value)}

  defp typed(%Regex{source: source, opts: options}),
    do: %{"type" => "regex", "source" => source, "options" => options}

  defp typed(value) when is_tuple(value),
    do: %{"type" => "tuple", "items" => value |> Tuple.to_list() |> Enum.map(&typed/1)}

  defp typed(value) when is_list(value), do: Enum.map(value, &typed/1)

  defp typed(value) when is_map(value) and not is_struct(value) do
    pairs = Enum.map(value, fn {key, item} -> [typed(key), typed(item)] end)
    %{"type" => "map", "entries" => Enum.sort_by(pairs, &:erlang.term_to_binary(hd(&1)))}
  end

  defp typed(_value), do: fail("unsupported_dynamic_value")

  defp digest(bytes), do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, bytes), case: :lower)
  defp unknown(reason), do: %{"schema" => @schema, "status" => "unknown", "reason" => reason}
end
