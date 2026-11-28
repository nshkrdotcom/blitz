# This script runs only in a disposable companion Elixir VM. Project input never
# reaches the caller as executable code or Erlang terms. Do not add environment
# reads, task invocation, application startup, or lock evaluation here.
defmodule BlitzIsolatedInspector do
  @schema "blitz-mix-inspection-v2"
  @limit 8 * 1024 * 1024

  def main do
    response = response_path(System.argv())

    result =
      try do
        request =
          response
          |> Kernel.<>(".request")
          |> File.read!()
          |> JSON.decode!()
          |> Map.put("response_path", response)

        true = request["schema"] == @schema
        System.argv(request["args"])
        Mix.start()
        set_context(request)

        {data, lock} =
          Mix.Project.in_project(:blitz_isolated_inspector, File.cwd!(), [], fn _module ->
            project(Mix.Project.config(), request)
          end)

        request = Map.put(request, "declarations", data["declarations"])
        materialization = materialization(data["declarations"], lock, data["paths"], request)
        Map.put(data, "materialization", materialization)
      rescue
        error -> unknown("inspection_failed:" <> Atom.to_string(error.__struct__))
      catch
        :throw, {:unknown, reason} -> unknown(reason)
        _kind, _reason -> unknown("inspection_failed")
      end

    encoded = JSON.encode!(result)

    encoded =
      if byte_size(encoded) <= @limit,
        do: encoded,
        else: JSON.encode!(unknown("response_too_large"))

    File.write!(response, encoded, [:binary, :exclusive])
  end

  defp response_path(["--", path]), do: path
  defp response_path([path]), do: path
  defp response_path(_args), do: raise(ArgumentError, "expected response path")

  defp set_context(request) do
    if env = request["mix_env"], do: Mix.env(String.to_atom(env))
    if target = request["mix_target"], do: Mix.target(String.to_atom(target))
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
    paths = paths(config, root, lockfile)

    {format_patterns, formatter_configs, format_opaque} =
      formatter_inputs(root, paths, request["args"])

    {credo_patterns, credo_opaque} = credo_inputs(root, paths)

    paths =
      paths
      |> Map.put("format_patterns", format_patterns)
      |> Map.put("credo_patterns", credo_patterns)
      |> Map.update!("config", &Enum.uniq(&1 ++ formatter_configs))

    opaque_tasks = Enum.uniq(opaque_tasks ++ format_opaque ++ credo_opaque)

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

        ast =
          case Code.string_to_quoted(bytes, file: lockfile) do
            {:ok, ast} -> ast
            _other -> fail("malformed_lock")
          end

        value = literal(ast)
        unless is_map(value), do: fail("lock_not_map")

        lock =
          Enum.reduce(value, %{}, fn {key, entry}, acc ->
            key = lock_key(key)
            if Map.has_key?(acc, key), do: fail("ambiguous_lock_key")
            validate_lock_entry(entry)
            Map.put(acc, key, entry)
          end)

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
       when is_atom(value) or is_binary(value) or is_integer(value) or is_float(value), do: value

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

  defp validate_lock_entry(entry) when is_tuple(entry) and tuple_size(entry) in [7, 8] do
    case Tuple.to_list(entry) do
      [:hex, package, version, checksum, managers, deps, repository | rest]
      when (is_atom(package) or is_binary(package)) and is_binary(version) and
             (is_binary(checksum) or is_nil(checksum)) and is_list(managers) and
             is_list(deps) and is_binary(repository) ->
        unless Enum.all?(managers, &is_atom/1), do: fail("invalid_hex_lock")
        unless Enum.all?(rest, &(is_nil(&1) or is_binary(&1))), do: fail("invalid_hex_lock")
        Enum.each(deps, &normalize_dep/1)
        typed(entry)
        :ok

      _other ->
        fail("invalid_hex_lock")
    end
  end

  defp validate_lock_entry(_entry), do: fail("unexpected_lock_entry")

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

        Enum.reduce(child_configs, {inputs ++ child_configs, [filename], seen}, fn pattern,
                                                                                   {patterns,
                                                                                    configs,
                                                                                    visited} ->
          Enum.reduce(
            Path.wildcard(pattern, match_dot: true),
            {patterns, configs, visited},
            fn child, {nested_patterns, nested_configs, nested_seen} ->
              {next_patterns, next_configs, next_seen} =
                formatter_file(child, root, paths, nested_seen)

              {nested_patterns ++ next_patterns, nested_configs ++ next_configs, next_seen}
            end
          )
        end)

      _other ->
        fail("unsupported_formatter_configuration")
    end
  end

  defp credo_inputs(root, paths) do
    try do
      case configuration_file(Path.join(root, ".credo.exs")) do
        :missing ->
          {[], []}

        %{configs: configurations} = configuration_root when is_list(configurations) ->
          required =
            selection_patterns(Map.get(configuration_root, :requires, []), root, root, paths)

          patterns =
            Enum.flat_map(configurations, fn
              configuration when is_map(configuration) ->
                files = Map.get(configuration, :files, %{})
                unless is_map(files), do: fail("unsupported_credo_inputs")
                included = Map.get(files, :included, ["lib/", "src/", "test/"])

                included =
                  Enum.map(included, fn value ->
                    if is_binary(value) and
                         (String.ends_with?(value, "/") or File.dir?(Path.expand(value, root))),
                       do: Path.join(value, "**/*"),
                       else: value
                  end)

                selection_patterns(included, root, root, paths) ++
                  selection_patterns(Map.get(configuration, :requires, []), root, root, paths)

              _other ->
                fail("unsupported_credo_configuration")
            end)

          {Enum.uniq(required ++ patterns), []}

        _other ->
          fail("unsupported_credo_configuration")
      end
    rescue
      _error -> {[], ["credo"]}
    catch
      :throw, {:unknown, _reason} -> {[], ["credo"]}
    end
  end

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
       when is_atom(value) or is_binary(value) or is_integer(value) or is_float(value), do: value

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

      Enum.each(Path.wildcard(absolute, match_dot: true), fn selected ->
        unless owned_selection?(selected, root, paths), do: fail("external_task_input_pattern")
      end)

      absolute
    end)
  end

  defp selection_patterns(_values, _directory, _root, _paths),
    do: fail("unsupported_task_input_patterns")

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
    try do
      env = if request["acquisition"], do: request["only"], else: Atom.to_string(Mix.env())
      target = Atom.to_string(Mix.target())
      applicable = Enum.filter(declarations, &applicable?(&1, env, target))

      {required, path_dependencies} =
        resolved_materialization(applicable, lock, paths, env, target, request)

      %{
        "status" => "ok",
        "required" => required,
        "path_dependencies" => path_dependencies,
        "env" => env,
        "target" => target
      }
    rescue
      _error -> %{"status" => "unknown", "reason" => "dependency_resolution_failed"}
    catch
      :throw, {:unknown, reason} -> %{"status" => "unknown", "reason" => reason}
    end
  end

  defp resolved_materialization([], _lock, _paths, _env, _target, _request), do: {[], []}

  defp resolved_materialization(applicable, lock, paths, env, target, request) do
    # Mix supplies the actual applicable dependency graph when its checkouts are
    # available. The literal Hex closure below also retains missing fetchable
    # nodes; unrelated lock keys never enter the required set.
    loaded = load_dependencies(env, target, lock, paths, request)
    loaded_by_app = Map.new(loaded, &{Atom.to_string(Map.fetch!(&1, :app)), &1})
    roots = Map.new(applicable, &{&1["app"], &1})

    {required, _seen} =
      collect_required(
        applicable,
        roots,
        loaded_by_app,
        lock,
        paths,
        env,
        target,
        %{},
        MapSet.new()
      )

    required = required |> Map.values() |> Enum.sort_by(& &1["app"])

    path_dependencies =
      for dependency <- loaded, Map.get(dependency, :scm) == Mix.SCM.Path do
        options = Map.get(dependency, :opts, [])
        destination = Keyword.fetch!(options, :dest)

        options =
          options
          |> Keyword.drop([:build, :dest, :lock, :checkout, :app_properties])
          |> Keyword.put(:path, destination)

        options =
          if Map.get(dependency, :system_env, []) == [],
            do: options,
            else: Keyword.put(options, :system_env, dependency.system_env)

        declarations([{dependency.app, dependency.requirement, options}], paths["root"], lock)
        |> hd()
      end

    {required, path_dependencies}
  end

  defp load_dependencies(env, target, lock, paths, request) do
    Code.ensure_loaded!(Mix.Dep)

    unless function_exported?(Mix.Dep, :load_on_environment, 1),
      do: fail("unsupported_mix_dependency_resolver")

    opts = [env: if(env, do: String.to_atom(env), else: nil), target: String.to_atom(target)]

    # Mix's own loader may evaluate its lockfile. Supply a new file containing
    # only our validated literal values, outside all observed project roots.
    # No executable expression from the original lockfile can reach that API.
    safe_lock = Path.join(Path.dirname(request["response_path"]), "validated.lock")
    atom_lock = Map.new(lock, fn {name, entry} -> {String.to_atom(name), entry} end)
    File.write!(safe_lock, atom_lock |> Macro.escape() |> Macro.to_string(), [:exclusive])

    Mix.Project.in_project(
      :blitz_isolated_resolution,
      paths["root"],
      [lockfile: safe_lock],
      fn _module ->
        current_declarations =
          declarations(Keyword.get(Mix.Project.config(), :deps, []), paths["root"], lock)

        if current_declarations != request["declarations"],
          do: fail("unstable_dynamic_declarations")

        apply(Mix.Dep, :load_on_environment, [opts])
      end
    )
  end

  defp collect_required([], _roots, _loaded, _lock, _paths, _env, _target, required, seen),
    do: {required, seen}

  defp collect_required(
         [declaration | rest],
         roots,
         loaded,
         lock,
         paths,
         env,
         target,
         required,
         seen
       ) do
    app = declaration["app"]
    declaration = if roots[app] && roots[app]["override"], do: roots[app], else: declaration

    cond do
      MapSet.member?(seen, app) ->
        collect_required(rest, roots, loaded, lock, paths, env, target, required, seen)

      declaration["optional"] and not Map.has_key?(roots, app) and not Map.has_key?(loaded, app) ->
        collect_required(rest, roots, loaded, lock, paths, env, target, required, seen)

      not applicable?(declaration, env, target) ->
        collect_required(rest, roots, loaded, lock, paths, env, target, required, seen)

      true ->
        dependency = loaded[app]
        validate_resolved(dependency)
        destination = dependency_path(dependency, declaration, paths)
        kind = if declaration["kind"] == "path", do: "path", else: "remote"
        locked = kind == "path" or Map.has_key?(lock, app)

        required =
          Map.put(required, app, %{
            "app" => app,
            "kind" => kind,
            "path" => destination,
            "locked" => locked
          })

        children = dependency_children(dependency, declaration, lock, destination)

        {required, seen} =
          collect_required(
            children,
            roots,
            loaded,
            lock,
            paths,
            declaration["env"],
            target,
            required,
            MapSet.put(seen, app)
          )

        collect_required(rest, roots, loaded, lock, paths, env, target, required, seen)
    end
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
  defp fail(reason), do: throw({:unknown, reason})
end

BlitzIsolatedInspector.main()
