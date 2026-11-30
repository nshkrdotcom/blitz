defmodule Blitz.MixWorkspace.MixInspector do
  @moduledoc false

  import Kernel, except: [inspect: 1, inspect: 2]

  alias Blitz.Command
  alias Blitz.MixWorkspace.{Environment, IsolatedInspector}
  alias Blitz.TestState.{FileFingerprint, Hash, Json, Observation, Probe, Store}

  @schema "blitz-mix-inspection-v2-config"
  @script Path.join(__DIR__, "inspector.exs")
  @source Path.join(__DIR__, "isolated_inspector.ex")
  @retained_bootstrap Path.join(__DIR__, "retained_bootstrap.exs")
  @maximum_response 8 * 1024 * 1024

  @spec inspect(Command.t(), keyword()) :: {:ok, map()} | {:unknown, term()}
  def inspect(command, opts \\ []) do
    case observe(command, opts) do
      {:ok, observation, _origin} -> {:ok, observation}
      {:unknown, _reason} = unknown -> unknown
    end
  end

  @doc false
  @spec observe(Command.t(), keyword()) ::
          {:ok, map(), :fresh | {:cached, map()}} | {:unknown, term()}
  def observe(command, opts) do
    with :ok <- explicit_context(command, opts),
         {:ok, pair} <- toolchain(command, opts),
         {:ok, root} <- FileFingerprint.canonical_root(command.cd || File.cwd!()),
         {:ok, restriction} <- acquisition_restriction(command.args) do
      slot = cache_slot(command, root, restriction, opts)
      cache_key = cache_key(slot, pair, opts)

      case cached(slot, cache_key, root, opts) do
        {:ok, %{"observation" => observation} = record} ->
          increment(opts, :inspector_cache_hits)
          {:ok, observation, {:cached, record}}

        :miss ->
          observe_cache_miss(command, root, pair, restriction, slot, cache_key, opts)
      end
    end
  rescue
    error -> {:unknown, {:inspector_error, error.__struct__}}
  catch
    :exit, _reason -> {:unknown, :inspector_exit}
  end

  defp observe_cache_miss(command, root, pair, restriction, slot, key, opts) do
    cond do
      opts[:cached_only?] ->
        {:unknown, :inspection_cache_miss}

      opts[:dispatch_inspection?] ->
        dispatch_inspection(command, root, pair, restriction, slot, key, opts)

      true ->
        result = run_inspector(command, root, pair, restriction, opts)
        Observation.invalidate(opts, [root | List.wrap(opts[:workspace_invalidators])])
        finish_observation(command, result, opts)
    end
  end

  defp dispatch_inspection(command, root, pair, restriction, slot, key, opts) do
    identity = {slot, key, opts[:inspection_before]}
    resumed = Process.get(:blitz_resumed_inspections, %{})

    case :ets.lookup(opts[:memo], {:inspection_reply, identity}) do
      [{{:inspection_reply, ^identity}, result, _root}] ->
        finish_observation(command, result, opts)

      [] when is_map_key(resumed, slot) ->
        {:unknown, :inspection_inputs_changed}

      [] ->
        throw(
          {:inspection_required,
           %{
             identity: identity,
             root: root,
             command: command,
             pair: pair,
             restriction: restriction,
             opts: opts
           }}
        )
    end
  end

  def execute_request(input) do
    case :ets.lookup(input.opts[:memo], :inspector_session_table) do
      [{_, table}] ->
        opts = Keyword.put(input.opts, :session_owner, table)

        request =
          input.command
          |> request(input.restriction, opts)
          |> Map.put(
            "request_id",
            Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
          )

        Blitz.MixWorkspace.InspectorSession.request(
          input.command,
          input.root,
          input.pair,
          request,
          @retained_bootstrap,
          opts,
          fn response ->
            with {:ok, decoded} <- decode_response(JSON.encode!(response), input.root),
                 true <- decoded["request_id"] == request["request_id"],
                 true <- decoded["context"]["env"] == request["mix_env"],
                 true <- decoded["context"]["target"] == (request["mix_target"] || "host") do
              {:ok, decoded}
            else
              false -> {:unknown, :inspection_context_mismatch}
              other -> other
            end
          end
        )
        |> case do
          {:ok, decoded} ->
            {:ok,
             decoded
             |> Map.drop(["request_id", "runtime"])
             |> Map.put("toolchain_identity", input.pair.identity)}

          {:unknown, _reason} ->
            run_inspector(input.command, input.root, input.pair, input.restriction, input.opts)
        end

      [] ->
        run_inspector(input.command, input.root, input.pair, input.restriction, input.opts)
    end
  end

  defp finish_observation(command, result, opts) do
    case result do
      {:ok, observation} ->
        unless Keyword.get(opts, :defer_cache, false) do
          cache_observation(command, observation, Keyword.get(opts, :input_hash), opts, :fresh)
        end

        {:ok, observation, :fresh}

      {:unknown, _reason} = unknown ->
        unknown
    end
  end

  defp explicit_context(command, opts) do
    case Map.get(Environment.effective(command, opts), "MIX_ENV") do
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

  @spec known_observation(Command.t(), keyword()) :: {:ok, map()} | :miss
  def known_observation(command, opts) do
    with {:ok, root} <- FileFingerprint.canonical_root(command.cd || File.cwd!()),
         {:ok, restriction} <- acquisition_restriction(command.args),
         slot = cache_slot(command, root, restriction, opts),
         {:ok, record} <- validated_record(slot, root, opts) do
      {:ok, record}
    else
      _other -> :miss
    end
  end

  # Only the structural validation of the immutable record is memoized.
  # The slot binds the root; the current input key and dependency guard are
  # still checked by cached/4 on every observation.
  defp validated_record(slot, root, opts) do
    case opts[:memo] do
      nil -> read_validated_record(slot, root, opts)
      table -> memoized_record(table, slot, root, opts)
    end
  end

  defp memoized_record(table, slot, root, opts) do
    case :ets.lookup(table, {:mix_inspection, slot}) do
      [{{:mix_inspection, ^slot}, record}] ->
        record

      [] ->
        record = read_validated_record(slot, root, opts)
        :ets.insert(table, {{:mix_inspection, slot}, record})
        record
    end
  end

  defp read_validated_record(slot, root, opts) do
    with {:ok, %{"observation" => observation, "digest" => digest} = record} <-
           disk_record(slot, opts),
         true <-
           Hash.valid?(digest) and digest == Hash.hash("inspection-observation", observation),
         :ok <- validate_response(observation, root),
         true <- reusable_observation?(observation) do
      {:ok, record}
    else
      _other -> :miss
    end
  rescue
    _error -> :miss
  end

  @spec cache_observation(
          Command.t(),
          map(),
          String.t() | nil,
          keyword(),
          :fresh | {:cached, map()}
        ) :: :ok | :changed
  def cache_observation(command, observation, input_hash, opts, origin) do
    with true <- cache_enabled?(opts),
         true <- reusable_observation?(observation),
         {:ok, restriction} <- acquisition_restriction(command.args),
         {:ok, root} <- FileFingerprint.canonical_root(command.cd || File.cwd!()),
         pair = %{identity: observation["toolchain_identity"]},
         slot = cache_slot(command, root, restriction, opts),
         key when is_binary(key) <-
           cache_key(slot, pair, Keyword.put(opts, :input_hash, input_hash)) do
      remember_observation(slot, key, root, observation, opts, origin)
    else
      _other -> :ok
    end
  end

  defp remember_observation(slot, key, root, observation, opts, origin) do
    guard = dependency_guard(observation, opts)

    record = %{
      "key" => key,
      "guard" => guard,
      "observation" => observation,
      "digest" => Hash.hash("inspection-observation", observation)
    }

    compare_or_remember(slot, root, record, opts, origin)
  end

  defp compare_or_remember(_slot, _root, record, _opts, {:cached, previous}),
    do: if(previous == record, do: :ok, else: :changed)

  defp compare_or_remember(slot, root, record, opts, :fresh) do
    if is_binary(record["guard"]) and validated_record(slot, root, opts) != {:ok, record} and
         Hash.valid?(record["digest"]) and validate_response(record["observation"], root) == :ok do
      remember(slot, record, opts)
    end

    :ok
  end

  @spec toolchain(Command.t(), keyword()) :: {:ok, map()} | {:unknown, term()}
  def toolchain(command, opts \\ []) do
    env = Environment.effective(command, opts)

    relative_path? =
      Enum.any?(String.split(env["PATH"] || "", ":"), &(Path.type(&1) != :absolute))

    relative_command? =
      Path.type(command.command) != :absolute and String.contains?(command.command, "/")

    cwd = if relative_path? or relative_command?, do: command.cd
    key = {:paired_toolchain, command.command, cwd, env["PATH"]}

    Observation.immutable(opts, key, fn ->
      read_toolchain(Environment.execution_command(command, opts))
    end)
  end

  defp read_toolchain(command) do
    if Path.basename(command.command) == "mix" do
      with {:ok, mix} <- executable(command.command, command),
           {:ok, contents} <- Probe.read(mix, 65_536),
           {:ok, shebang} <- standard_mix_launcher(contents),
           {:ok, elixir} <- companion_path(mix),
           :ok <- verify_shebang(shebang, elixir, command),
           {:ok, elixir_contents} <- Probe.read(elixir, 1024 * 1024),
           {:ok, launcher} <- File.read(@script),
           {:ok, source} <- File.read(@source),
           {:ok, retained} <- File.read(@retained_bootstrap),
           {IsolatedInspector, beam, _path} <- :code.get_object_code(IsolatedInspector) do
        runtime = IsolatedInspector.compiled_runtime()

        {:ok,
         %{
           mix: mix,
           elixir: elixir,
           inspector_beam: beam,
           inspector_runtime: runtime,
           identity:
             Hash.hash(
               "inspector-toolchain",
               {mix, Hash.bytes(contents), elixir, Hash.bytes(elixir_contents),
                Hash.bytes(launcher), Hash.bytes(retained), Hash.bytes(source), Hash.bytes(beam),
                runtime}
             )
         }}
      else
        {:unknown, _reason} = unknown -> unknown
        {:error, reason} -> {:unknown, {:toolchain_read, reason}}
        :error -> {:unknown, :inspector_artifact_unavailable}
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

  defp run_inspector(command, root, pair, restriction, opts) do
    Probe.with_temp(fn directory ->
      response = Path.join(directory, "response.json")

      request =
        command
        |> request(restriction, opts)
        |> Map.put("inspector_runtime", pair.inspector_runtime)
        |> Map.put("request_id", Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false))

      File.write!(response <> ".request", JSON.encode!(request))
      File.write!(response <> ".beam", pair.inspector_beam, [:binary, :exclusive])
      increment(opts, :inspector_subprocesses)

      child =
        Command.new(%{
          id: "blitz-mix-inspector",
          command: pair.elixir,
          args: [@script, "--", response],
          cd: root,
          env: command.env,
          resources: %{cpu: 1, memory_mib: 384}
        })

      read_inspection(
        Environment.execution_command(child, opts),
        response,
        root,
        pair,
        request,
        opts
      )
    end)
  end

  defp read_inspection(child, response, root, pair, request, opts) do
    with {:ok, _result} <- execute_inspector(child, opts),
         {:ok, bytes} <- Probe.read(response, @maximum_response),
         {:ok, decoded} <- decode_response(bytes, root),
         true <- decoded["request_id"] == request["request_id"],
         true <- decoded["context"]["env"] == request["mix_env"],
         true <- decoded["context"]["target"] == (request["mix_target"] || "host"),
         true <- decoded["toolchain"] == decoded["runtime"] do
      {:ok,
       decoded
       |> Map.drop(["request_id", "runtime"])
       |> Map.put("toolchain_identity", pair.identity)}
    else
      false -> {:unknown, :inspection_context_mismatch}
      other -> other
    end
  end

  defp execute_inspector(child, opts) do
    started = System.monotonic_time(:millisecond)

    try do
      Probe.execute(child, timeout: Keyword.get(opts, :inspector_timeout, 10_000))
    after
      increment(opts, :inspector_process_ms, System.monotonic_time(:millisecond) - started)
    end
  end

  defp request(command, restriction, opts) do
    env = Environment.effective(command, opts)

    %{
      "schema" => @schema,
      "args" => configuration_args(command),
      "acquisition" => restriction.acquisition?,
      "only" => restriction.only,
      "resolution_lockfile" => Keyword.get(opts, :resolution_lockfile),
      "mix_env" => Map.get(env, "MIX_ENV"),
      "mix_target" => Map.get(env, "MIX_TARGET")
    }
  end

  defp decode_json(bytes) do
    case Json.decode(bytes) do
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
      data["paths"]["root"] == root and data["paths"]["mix"] == Path.join(root, "mix.exs") and
      valid_paths?(data["paths"], root) and valid_toolchain?(data["toolchain"]) and
      valid_configuration?(data["semantic_config"])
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
         "path_dependencies" => path_dependencies,
         "path_projects" => path_projects
       })
       when is_list(required) and is_list(path_dependencies) do
    valid_declarations?(path_dependencies) and
      Enum.all?(path_dependencies, &(&1["kind"] == "path")) and
      valid_path_projects?(path_projects, path_dependencies) and
      Enum.all?(required, &valid_required?/1) and
      complete_path_graph?(required, path_dependencies)
  end

  defp valid_materialization?(_materialization), do: false

  defp valid_required?(%{"app" => app, "path" => path, "kind" => kind, "locked" => locked}) do
    is_binary(app) and app != "" and is_binary(path) and Path.type(path) == :absolute and
      kind in ["path", "remote"] and is_boolean(locked)
  end

  defp valid_required?(_entry), do: false

  defp complete_path_graph?(required, dependencies) do
    selected = for %{"kind" => "path"} = entry <- required, do: {entry["app"], entry["path"]}
    declared = Enum.map(dependencies, &{&1["app"], &1["path"]})
    apps = Enum.map(required, & &1["app"])

    Enum.sort(selected) == Enum.sort(declared) and length(apps) == length(Enum.uniq(apps))
  end

  defp valid_path_projects?(%{"status" => "unknown", "reason" => reason}, _dependencies),
    do: is_binary(reason)

  defp valid_path_projects?(%{"status" => "ok", "projects" => projects}, dependencies)
       when is_list(projects) do
    apps = Enum.map(dependencies, & &1["app"])

    Enum.all?(projects, &valid_path_project?/1) and
      Enum.sort(Enum.map(projects, & &1["app"])) == Enum.sort(apps) and
      length(apps) == length(Enum.uniq(apps))
  end

  defp valid_path_projects?(_projects, _dependencies), do: false

  defp valid_path_project?(%{
         "app" => app,
         "direct" => direct,
         "mix_digest" => mix_digest,
         "context" => %{"env" => env, "target" => target},
         "paths" => %{"root" => root} = paths,
         "lock" => lock,
         "declarations" => declarations,
         "semantic_config" => config
       })
       when is_binary(app) and is_boolean(direct) and is_binary(env) and is_binary(target) and
              is_binary(root) and is_list(declarations) and is_map(config) do
    valid_path_project_details?(app, mix_digest, root, paths, lock, declarations, config)
  end

  defp valid_path_project?(_project), do: false

  defp valid_path_project_details?(app, mix_digest, root, paths, lock, declarations, config) do
    app != "" and Path.type(root) == :absolute and Hash.valid?(mix_digest) and
      valid_paths?(paths, root) and valid_lock?(lock) and valid_declarations?(declarations) and
      valid_configuration?(config)
  end

  defp reusable_observation?(%{
         "materialization" => %{"status" => "ok", "path_projects" => %{"status" => "ok"}}
       }),
       do: true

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

  # A slot replaces its previous observation. The content key additionally binds
  # current configuration inputs, selectors, effective environment and paired VM.
  defp cache_slot(command, root, restriction, opts) do
    Hash.hash("mix-inspection-slot", {
      root,
      Environment.selected(command, opts),
      configuration_args(command),
      restriction,
      Keyword.get(opts, :resolution_lockfile),
      Keyword.get(opts, :extra_config_inputs)
    })
  end

  defp cache_key(slot, pair, opts) do
    case Keyword.get(opts, :input_hash) do
      nil ->
        nil

      input_hash ->
        Hash.hash("mix-inspection-cache-v2-config", {
          slot,
          input_hash,
          pair.identity,
          Keyword.get(opts, :resolution_lock_hash),
          System.version(),
          System.otp_release()
        })
    end
  end

  defp cached(_slot, nil, _root, _opts), do: :miss

  defp cached(slot, key, root, opts) do
    candidate =
      Keyword.get_lazy(opts, :inspection_candidate, fn -> validated_record(slot, root, opts) end)

    with {:ok, %{"key" => ^key, "guard" => guard, "observation" => observation} = record} <-
           candidate,
         true <- is_binary(guard),
         ^guard <- dependency_guard(observation, opts) do
      {:ok, record}
    else
      _other -> :miss
    end
  end

  defp cache_enabled?(opts),
    do: not is_nil(opts[:memo]) or not is_nil(opts[:inspection_store])

  defp disk_record(slot, opts) do
    case Keyword.get(opts, :inspection_store) do
      %Store{} = store -> Store.inspection(store, slot)
      _other -> :miss
    end
  end

  defp remember(slot, record, opts) do
    if table = Keyword.get(opts, :memo) do
      :ets.insert(table, {{:mix_inspection, slot}, {:ok, record}})
    end

    # Only the owner publishes. Workers return candidate records.
    case Keyword.get(opts, :inspection_store) do
      %Store{owner: owner} = store when is_pid(owner) ->
        # Raw dependency declarations can contain credentials. Keep observations
        # with explicit dependency environments in the invocation-local memo only.
        observation = record["observation"]
        graph = observation["materialization"]

        declarations =
          observation["declarations"] ++
            graph["path_dependencies"] ++
            Enum.flat_map(graph["path_projects"]["projects"], & &1["declarations"])

        if Enum.all?(declarations, &(&1["system_env"] == [])) and
             byte_size(JSON.encode!(record)) < @maximum_response - 1 do
          defer_or_publish(store, slot, record)
        end

      _other ->
        :ok
    end
  end

  defp defer_or_publish(store, slot, record) do
    if store.owner == self() do
      Store.put_inspection!(store, slot, record)
    else
      Process.put(:blitz_pending_inspections, [
        {slot, record} | Process.get(:blitz_pending_inspections, [])
      ])
    end
  end

  # Use the same canonical declared root scope for path project observations.
  # Resolved configuration metadata remains advisory until its guard is current.
  @doc false
  def path_project_opts(inspection, opts) do
    projects = inspection["materialization"]["path_projects"]["projects"]
    roots = Enum.map(projects, & &1["paths"]["root"])

    Keyword.take(opts, [
      :store_dir,
      :counters,
      :git_options,
      :observation_cache,
      :fresh_observation?,
      :metadata_only?,
      :extra_config_inputs
    ]) ++
      [declared_roots: Enum.sort(Enum.uniq(List.wrap(opts[:active_roots]) ++ roots))]
  end

  @doc false
  def extra_config_inputs_for(root, opts),
    do: Map.get(Keyword.get(opts, :extra_config_inputs, %{}), root, [])

  @doc false
  def configuration_args(command) do
    case argument_inputs(command) do
      [] -> []
      [path] -> ["format", "--dot-formatter", path]
    end
  end

  # Configuration guards select conventional and explicitly declared inputs.
  # Validation uses the same generation-scoped facts, with its own selections.
  defp dependency_guard(observation, opts) do
    graph = observation["materialization"]
    projects = Map.new(graph["path_projects"]["projects"], &{&1["app"], &1})
    required = Enum.sort_by(graph["required"], & &1["app"])
    roots = Enum.map(required, & &1["path"])

    remote_opts =
      Keyword.take(opts, [:store_dir, :counters, :observation_cache, :fresh_observation?]) ++
        [declared_roots: Enum.uniq(roots)]

    path_opts = path_project_opts(observation, opts)

    required
    |> Enum.reduce_while([], fn entry, acc ->
      project = projects[entry["app"]]
      declared = extra_config_inputs_for(get_in(project, ["paths", "root"]), opts)
      file_opts = if project, do: path_opts, else: remote_opts
      guard_dependency(entry, project, file_opts, declared, acc)
    end)
    |> case do
      nil -> nil
      values -> Hash.hash("resolved-mix-inspection-dependencies", values)
    end
  end

  defp guard_dependency(entry, project, opts, declared, values) do
    case dependency_digest(entry, project, opts, declared) do
      digest when is_binary(digest) ->
        {:cont, [{entry["app"], entry["path"], digest} | values]}

      _unknown ->
        {:halt, nil}
    end
  end

  defp dependency_digest(
         %{"kind" => "path", "path" => path},
         %{"paths" => %{"root" => root} = paths} = project,
         opts,
         declared
       ) do
    expected = [{paths["mix"], project["mix_digest"]}, {paths["lock"], project["lock"]["digest"]}]

    case FileFingerprint.canonical_root(path) do
      {:ok, ^root} ->
        dependency_files(root, paths, Keyword.put(opts, :expected_contents, expected), declared)

      _other ->
        nil
    end
  end

  defp dependency_digest(%{"kind" => "remote", "path" => path}, nil, opts, declared) do
    case FileFingerprint.canonical_root(path) do
      {:ok, root} -> dependency_files(root, nil, opts, declared)
      _other -> nil
    end
  end

  defp dependency_digest(_entry, _paths, _opts, _declared), do: nil

  defp dependency_files(root, paths, opts, declared) do
    file_opts = if paths, do: opts ++ FileFingerprint.configured_opts(root, paths), else: opts
    input = FileFingerprint.configuration_inputs(root, List.wrap(declared), file_opts)
    expected = Keyword.get(opts, :expected_contents, [])

    if input.reasons == [] and FileFingerprint.matches_contents?(input.entries, root, expected),
      do: input.hash
  end

  defp increment(opts, key, amount \\ 1) do
    if table = Keyword.get(opts, :counters), do: :ets.update_counter(table, key, amount, {key, 0})
  end
end
