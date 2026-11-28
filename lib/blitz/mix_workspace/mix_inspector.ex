defmodule Blitz.MixWorkspace.MixInspector do
  @moduledoc false

  import Kernel, except: [inspect: 1, inspect: 2]

  alias Blitz.Command
  alias Blitz.TestState.{FileFingerprint, Hash, Probe}

  @schema "blitz-mix-inspection-v2"
  @script Path.join(__DIR__, "inspector.exs")
  @maximum_response 8 * 1024 * 1024

  @spec inspect(Command.t(), keyword()) :: {:ok, map()} | {:unknown, term()}
  def inspect(command, opts \\ []) do
    with :ok <- explicit_context(command),
         {:ok, pair} <- toolchain(command),
         {:ok, root} <- FileFingerprint.canonical_root(command.cd || File.cwd!()),
         {:ok, restriction} <- acquisition_restriction(command.args) do
      cache_key = cache_key(command, root, pair, restriction, opts)

      case cached(Keyword.get(opts, :memo), cache_key) do
        {:ok, observation} -> {:ok, observation}
        :miss -> run_inspector(command, root, pair, restriction, cache_key, opts)
      end
    end
  rescue
    error -> {:unknown, {:inspector_error, error.__struct__}}
  catch
    :exit, _reason -> {:unknown, :inspector_exit}
  end

  defp explicit_context(command) do
    case Map.get(Map.new(command.env), "MIX_ENV") do
      env when is_binary(env) and byte_size(env) > 0 -> :ok
      _other -> {:unknown, :unresolved_mix_cli_environment}
    end
  end

  @spec argument_inputs(Command.t()) :: [String.t()]
  def argument_inputs(%{args: ["format" | args], cd: cwd}) do
    case formatter_path(args, nil) do
      nil -> []
      path -> [Path.expand(path, cwd || File.cwd!())]
    end
  end

  def argument_inputs(_command), do: []

  defp formatter_path([], path), do: path
  defp formatter_path(["--dot-formatter", value | rest], _path), do: formatter_path(rest, value)

  defp formatter_path(["--dot-formatter=" <> value | rest], _path),
    do: formatter_path(rest, value)

  defp formatter_path([_other | rest], path), do: formatter_path(rest, path)

  @spec decode_response(binary(), String.t()) :: {:ok, map()} | {:unknown, term()}
  def decode_response(bytes, root)
      when is_binary(bytes) and byte_size(bytes) <= @maximum_response do
    with {:ok, data} <- decode_json(bytes), :ok <- validate_response(data, root), do: {:ok, data}
  rescue
    _error -> {:unknown, :malformed_inspector_response}
  end

  def decode_response(_bytes, _root), do: {:unknown, :probe_response_too_large}

  @spec known_paths(Command.t(), keyword()) :: map() | nil
  def known_paths(command, opts) do
    case Keyword.get(opts, :memo) do
      nil ->
        nil

      table ->
        key = path_context(command)

        case :ets.lookup(table, {:mix_inspection_paths, key}) do
          [{{:mix_inspection_paths, ^key}, paths}] -> paths
          [] -> nil
        end
    end
  end

  @spec cache_observation(Command.t(), map(), String.t() | nil, keyword()) :: :ok
  def cache_observation(command, observation, input_hash, opts) do
    case acquisition_restriction(command.args) do
      {:ok, restriction} ->
        root = Path.expand(command.cd || File.cwd!())
        pair = %{identity: observation["toolchain_identity"]}

        key =
          cache_key(command, root, pair, restriction, Keyword.put(opts, :input_hash, input_hash))

        remember_observation(command, observation, key, opts)

      _unknown ->
        :ok
    end
  end

  defp remember_observation(command, observation, key, opts) do
    if reusable_observation?(observation),
      do: remember(Keyword.get(opts, :memo), key, observation)

    remember_paths(command, observation, opts)
    :ok
  end

  @spec toolchain(Command.t()) :: {:ok, map()} | {:unknown, term()}
  def toolchain(command) do
    if Path.basename(command.command) == "mix" do
      with {:ok, mix} <- executable(command.command, command),
           {:ok, contents} <- Probe.read(mix, 65_536),
           {:ok, shebang} <- standard_mix_launcher(contents),
           {:ok, elixir} <- companion_path(mix),
           :ok <- verify_shebang(shebang, elixir, command),
           {:ok, elixir_contents} <- Probe.read(elixir, 1024 * 1024),
           {:ok, inspector} <- File.read(@script) do
        {:ok,
         %{
           mix: mix,
           elixir: elixir,
           identity:
             Hash.hash(
               "inspector-toolchain",
               {mix, Hash.bytes(contents), elixir, Hash.bytes(elixir_contents),
                Hash.bytes(inspector)}
             )
         }}
      else
        {:unknown, _reason} = unknown -> unknown
        {:error, reason} -> {:unknown, {:toolchain_read, reason}}
      end
    else
      {:unknown, :nonstandard_mix_executable}
    end
  end

  @spec acquisition_restriction([String.t()]) :: {:ok, map()} | {:unknown, term()}
  def acquisition_restriction(["deps.get" | args]),
    do: acquisition_args(args, %{acquisition?: true, only: nil})

  def acquisition_restriction(_args), do: {:ok, %{acquisition?: false, only: nil}}

  defp acquisition_args([], restriction), do: {:ok, restriction}

  defp acquisition_args(["--only", value | rest], restriction) when byte_size(value) > 0 do
    if String.starts_with?(value, "-"),
      do: {:unknown, :invalid_acquisition_environment},
      else: acquisition_args(rest, %{restriction | only: value})
  end

  defp acquisition_args(["--only=" <> value | rest], restriction) when byte_size(value) > 0,
    do: acquisition_args(rest, %{restriction | only: value})

  defp acquisition_args([flag | rest], restriction)
       when flag in ["--check-locked", "--no-archives-check", "--color", "--no-color"],
       do: acquisition_args(rest, restriction)

  defp acquisition_args(_args, _restriction), do: {:unknown, :unsupported_acquisition_arguments}

  defp run_inspector(command, root, pair, restriction, cache_key, opts) do
    Probe.with_temp(fn directory ->
      response = Path.join(directory, "response.json")
      request = request(command, restriction, opts)
      File.write!(response <> ".request", JSON.encode!(request))
      increment(opts, :inspector_subprocesses)

      child =
        Command.new(%{
          id: "blitz-mix-inspector",
          command: pair.elixir,
          args: [@script, "--", response],
          cd: root,
          env: command.env,
          resources: %{cpu: 1, memory_mib: 128}
        })

      read_inspection(child, response, root, {command, pair, cache_key, opts})
    end)
  end

  defp read_inspection(child, response, root, {command, pair, cache_key, opts}) do
    with {:ok, _result} <- Probe.execute(child, timeout: 10_000),
         {:ok, bytes} <- Probe.read(response, @maximum_response),
         {:ok, decoded} <- decode_response(bytes, root) do
      observation = Map.put(decoded, "toolchain_identity", pair.identity)
      remember_observation(command, observation, cache_key, opts)
      {:ok, observation}
    end
  end

  defp request(command, restriction, opts) do
    env = Map.new(command.env)

    %{
      "schema" => @schema,
      "task" => List.first(command.args),
      "args" => Keyword.get(opts, :project_argv, command.args),
      "acquisition" => restriction.acquisition?,
      "only" => restriction.only,
      "resolution_lockfile" => Keyword.get(opts, :resolution_lockfile),
      "mix_env" => Map.get(env, "MIX_ENV"),
      "mix_target" => Map.get(env, "MIX_TARGET")
    }
  end

  defp decode_json(bytes) do
    case JSON.decode(bytes) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _other -> {:unknown, :malformed_inspector_json}
    end
  end

  defp validate_response(%{"schema" => @schema, "status" => "unknown", "reason" => reason}, _root)
       when is_binary(reason),
       do: {:unknown, {:mix_inspection, reason}}

  defp validate_response(%{"schema" => @schema, "status" => "ok"} = data, root) do
    required = [
      "context",
      "paths",
      "lock",
      "resolution_lock",
      "materialization",
      "toolchain",
      "semantic_config"
    ]

    lists = ["declarations", "aliases", "opaque_tasks"]

    valid? = Enum.all?(required, &is_map(data[&1])) and Enum.all?(lists, &is_list(data[&1]))

    if valid? and valid_project?(data, root) and valid_dependency_data?(data) do
      :ok
    else
      {:unknown, :invalid_inspector_schema}
    end
  end

  defp validate_response(_data, _root), do: {:unknown, :invalid_inspector_status}

  defp valid_project?(data, root) do
    is_binary(data["context"]["env"]) and is_binary(data["context"]["target"]) and
      Enum.all?(data["aliases"], &is_binary/1) and Enum.all?(data["opaque_tasks"], &is_binary/1) and
      data["paths"]["root"] == root and valid_paths?(data["paths"], root) and
      valid_toolchain?(data["toolchain"]) and valid_configuration?(data["semantic_config"])
  end

  defp valid_dependency_data?(data) do
    valid_lock?(data["lock"]) and valid_lock?(data["resolution_lock"]) and
      valid_declarations?(data["declarations"]) and
      valid_materialization?(data["materialization"])
  end

  defp valid_lock?(%{"status" => status, "entries" => entries, "digest" => digest}) do
    status in ["ok", "missing"] and is_map(entries) and
      (Hash.valid?(digest) or (status == "missing" and is_nil(digest))) and
      Enum.all?(entries, fn {key, value} ->
        is_binary(key) and key != "" and match?(%{"type" => "tuple"}, value) and typed?(value)
      end)
  end

  defp valid_lock?(_lock), do: false

  defp valid_declarations?(declarations) do
    Enum.all?(declarations, &valid_declaration?/1)
  end

  defp valid_declaration?(
         %{"app" => app, "kind" => kind, "options" => options, "env" => env} = dep
       ) do
    is_binary(app) and app != "" and kind in ["path", "git", "hex"] and
      is_list(options) and is_binary(env) and env != "" and
      valid_dependency_options?(dep, options) and valid_dependency_path?(kind, dep["path"])
  end

  defp valid_declaration?(_declaration), do: false

  defp valid_dependency_options?(dep, options) do
    typed?(dep["requirement"]) and typed?(dep["lock"]) and
      is_boolean(dep["optional"]) and is_boolean(dep["override"]) and
      restriction?(dep["only"]) and restriction?(dep["targets"]) and
      valid_system_env?(dep["system_env"]) and Enum.all?(options, &option?/1)
  end

  defp valid_system_env?(env), do: is_list(env) and Enum.all?(env, &environment_pair?/1)

  defp valid_dependency_path?("path", path), do: is_binary(path) and Path.type(path) == :absolute
  defp valid_dependency_path?(_kind, _path), do: true

  defp valid_materialization?(%{"status" => "unknown", "reason" => reason}), do: is_binary(reason)

  defp valid_materialization?(%{
         "status" => "ok",
         "required" => required,
         "path_dependencies" => path_dependencies
       })
       when is_list(required) and is_list(path_dependencies) do
    valid_declarations?(path_dependencies) and
      Enum.all?(required, fn
        %{"app" => app, "path" => path, "kind" => kind, "locked" => locked} ->
          is_binary(app) and app != "" and is_binary(path) and Path.type(path) == :absolute and
            kind in ["path", "remote"] and is_boolean(locked)

        _other ->
          false
      end)
  end

  defp valid_materialization?(_materialization), do: false

  defp reusable_observation?(%{"materialization" => %{"status" => "ok"}}), do: true
  defp reusable_observation?(_observation), do: false

  defp valid_paths?(paths, root) do
    singles = ["root", "mix", "lock", "deps", "build"]

    lists = [
      "source",
      "test",
      "config",
      "docs",
      "docs_inputs",
      "outputs",
      "format_patterns",
      "credo_patterns"
    ]

    Enum.all?(singles, &(is_binary(paths[&1]) and Path.type(paths[&1]) == :absolute)) and
      Enum.all?(lists, fn key ->
        is_list(paths[key]) and
          Enum.all?(paths[key], &(is_binary(&1) and Path.type(&1) == :absolute))
      end) and
      Enum.all?(paths["outputs"], &(root != &1 and not String.starts_with?(root, &1 <> "/")))
  end

  defp valid_toolchain?(toolchain),
    do: Enum.all?(["elixir", "otp", "erts"], &(is_binary(toolchain[&1]) and toolchain[&1] != ""))

  defp valid_configuration?(config),
    do:
      Map.has_key?(config, "common") and
        Enum.all?(config, fn {key, value} ->
          key in ["common", "docs", "dialyzer", "test_coverage"] and typed?(value)
        end)

  defp restriction?(nil), do: true
  defp restriction?(values), do: is_list(values) and Enum.all?(values, &is_binary/1)
  defp environment_pair?([key, value]), do: is_binary(key) and is_binary(value)
  defp environment_pair?(_other), do: false

  defp option?(%{"key" => key, "value" => value} = option),
    do: map_size(option) == 2 and is_binary(key) and typed?(value)

  defp option?(_option), do: false

  defp typed?(value) when value in [nil, true, false], do: true

  defp typed?(value) when is_binary(value) or is_number(value), do: true

  defp typed?(value) when is_list(value), do: Enum.all?(value, &typed?/1)

  defp typed?(%{"type" => "atom", "value" => value} = term),
    do: map_size(term) == 2 and is_binary(value)

  defp typed?(%{"type" => "tuple", "items" => items} = term),
    do: map_size(term) == 2 and is_list(items) and Enum.all?(items, &typed?/1)

  defp typed?(%{"type" => "regex", "source" => source, "options" => options} = term),
    do: map_size(term) == 3 and is_binary(source) and is_binary(options)

  defp typed?(%{"type" => "map", "entries" => entries} = term) do
    map_size(term) == 2 and is_list(entries) and
      Enum.all?(entries, fn
        [key, value] -> typed?(key) and typed?(value)
        _other -> false
      end)
  end

  defp typed?(_value), do: false

  defp executable(name, command) do
    candidate =
      cond do
        Path.type(name) == :absolute -> name
        String.contains?(name, "/") -> Path.expand(name, command.cd || File.cwd!())
        true -> find_in_path(name, command.env, command.cd || File.cwd!())
      end

    if candidate,
      do: FileFingerprint.canonical_path(candidate),
      else: {:unknown, :executable_unavailable}
  end

  defp find_in_path(name, env, cwd) do
    case Map.fetch(Map.new(env), "PATH") do
      {:ok, nil} ->
        nil

      {:ok, path} ->
        path
        |> String.split(if(match?({:win32, _}, :os.type()), do: ";", else: ":"))
        |> Enum.map(&Path.join(Path.expand(&1, cwd), name))
        |> Enum.find(&executable_file?/1)

      :error ->
        System.find_executable(name)
    end
  end

  defp executable_file?(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} -> :erlang.band(mode, 0o111) != 0
      _other -> false
    end
  end

  defp standard_mix_launcher(contents) do
    case String.split(contents, "\n") do
      ["#!" <> shebang | body] ->
        statements =
          body
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == "" or String.starts_with?(&1, "#")))

        if statements in [["Mix.start()", "Mix.CLI.main()"], ["Mix.CLI.main()"]],
          do: {:ok, String.trim(shebang)},
          else: {:unknown, :custom_mix_launcher}

      _other ->
        {:unknown, :custom_mix_launcher}
    end
  end

  defp companion_path(mix),
    do: FileFingerprint.canonical_path(Path.join(Path.dirname(mix), "elixir"))

  defp verify_shebang("/usr/bin/env elixir", companion, command) do
    case executable("elixir", command) do
      {:ok, ^companion} -> :ok
      _other -> {:unknown, :companion_toolchain_mismatch}
    end
  end

  defp verify_shebang(shebang, companion, _command) do
    case FileFingerprint.canonical_path(shebang) do
      {:ok, ^companion} -> :ok
      _other -> {:unknown, :companion_toolchain_mismatch}
    end
  end

  defp cache_key(command, root, pair, restriction, opts) do
    case Keyword.get(opts, :input_hash) do
      nil ->
        nil

      input_hash ->
        Hash.hash(
          "mix-inspection-cache",
          {root, input_hash, pair.identity, Map.new(command.env), command.args,
           Keyword.get(opts, :project_argv, command.args), restriction,
           Keyword.get(opts, :resolution_lockfile), Keyword.get(opts, :resolution_lock_hash),
           Keyword.get(opts, :generation, 0)}
        )
    end
  end

  defp cached(nil, _key), do: :miss
  defp cached(_table, nil), do: :miss

  defp cached(table, key) do
    case :ets.lookup(table, {:mix_inspection, key}) do
      [{{:mix_inspection, ^key}, observation}] -> {:ok, observation}
      [] -> :miss
    end
  end

  defp remember(nil, _key, _value), do: :ok
  defp remember(_table, nil, _value), do: :ok
  defp remember(table, key, value), do: :ets.insert(table, {{:mix_inspection, key}, value})

  defp path_context(command),
    do:
      Hash.hash(
        "inspection-path-context",
        {Path.expand(command.cd || File.cwd!()), Map.new(command.env)}
      )

  defp remember_paths(command, observation, opts) do
    if table = Keyword.get(opts, :memo) do
      :ets.insert(table, {{:mix_inspection_paths, path_context(command)}, observation["paths"]})
    end
  end

  defp increment(opts, key) do
    if table = Keyword.get(opts, :counters), do: :ets.update_counter(table, key, 1, {key, 0})
  end
end
