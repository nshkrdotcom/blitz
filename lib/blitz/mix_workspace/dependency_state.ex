defmodule Blitz.MixWorkspace.DependencyState do
  @moduledoc false

  alias Blitz.{Command, ProcessExecution}

  @inspection_timeout 15_000
  @max_response_bytes 8 * 1024 * 1024
  @max_inspection_output 1024 * 1024

  # A small literal fast path for conventional, self-contained Mix projects.
  # Never execute project code in the coordinator VM. Anything beyond this
  # restricted syntax is evaluated in a fresh child with the command's env.
  def observe(root, command, timeout \\ :infinity) do
    observe_until(root, command, deadline(timeout))
  end

  def observe_until(root, command, deadline) do
    with {:ok, config} <- configuration(root, command, deadline),
         {:ok, lock} <- read_lock(config.lockfile) do
      deps = config.deps

      {:ok,
       %{
         declarations: deps,
         deps_path: config.deps_path,
         lockfile: config.lockfile,
         lock: lock,
         aliases: config.aliases
       }}
    end
  rescue
    _ -> :unknown
  end

  # Unknown is neither proof of completeness nor permission to mutate.
  # Ordinary planning only reads literal configuration and filesystem state.
  # Impact (and explicitly requested inspected preflight) may evaluate Mix
  # configuration under the existing shared discovery deadline.
  def acquisition_status(%Command{} = command, deadline, inspect?) do
    root = command.cd || File.cwd!()

    case configuration(root, command, deadline, inspect?) do
      {:ok, config} ->
        with {:ok, lock} <- read_lock(config.lockfile) do
          if File.regular?(config.lockfile) and not File.dir?(config.deps_path) do
            :needed
          else
            key =
              {Blitz.MixWorkspace.canonical_path(root), effective(command, "MIX_ENV") || "dev"}

            case requirements(config.deps, command, deadline, inspect?, MapSet.new([key]), []) do
              {:ok, names, _visited} ->
                missing? =
                  Enum.any?(required_packages(names, lock), fn name ->
                    not Map.has_key?(lock, name) or
                      not File.dir?(Path.join(config.deps_path, name))
                  end)

                if missing?, do: :needed, else: :ready

              :unknown ->
                :unknown
            end
          end
        end

      :unknown when not inspect? ->
        # Preserve the released missing-directory bootstrap heuristic only
        # when the project exposes fixed paths and an actual readable lock.
        # Do not infer active package declarations from the entire lock.
        missing_directory(root, command)

      :unknown ->
        :unknown
    end
  rescue
    _ -> :unknown
  end

  defp missing_directory(root, command) do
    with {:ok, fields, forms} <- fixed_project(root),
         lockfile when is_binary(lockfile) <-
           fixed_path(Keyword.get(fields, :lockfile, "mix.lock"), forms, command),
         deps when is_binary(deps) <-
           effective(command, "MIX_DEPS_PATH") ||
             fixed_path(Keyword.get(fields, :deps_path, "deps"), forms, command),
         path = Path.expand(lockfile, root),
         true <- File.regular?(path),
         {:ok, _} <- read_lock(path),
         false <- File.dir?(Path.expand(deps, root)) do
      :needed
    else
      _ -> :unknown
    end
  end

  defp fixed_path(path, _forms, _command) when is_binary(path), do: path

  defp fixed_path(value, forms, command) do
    with {:ok, functions, _attrs} <- literal_forms(forms, %{}, %{}),
         %{project: {:def, _, attrs}} <- functions do
      context = %{
        env: effective(command, "MIX_ENV") || "dev",
        target: effective(command, "MIX_TARGET") || "host"
      }

      project_value(value, {attrs, context}, functions, MapSet.new([:project]))
    else
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  defp requirements(deps, command, deadline, inspect?, visited, names) do
    Enum.reduce_while(deps, {:ok, names, visited}, fn dep, {:ok, names, seen} ->
      if is_nil(dep.path) do
        {:cont, {:ok, [dep.app | names], seen}}
      else
        key = {Blitz.MixWorkspace.canonical_path(dep.path), dep.env}

        if MapSet.member?(seen, key) do
          {:cont, {:ok, names, seen}}
        else
          env =
            Command.normalize_env([
              {"MIX_ENV", dep.env} | List.keydelete(command.env, "MIX_ENV", 0)
            ])

          child = %{command | env: env, cd: dep.path}

          with {:ok, config} <- configuration(dep.path, child, deadline, inspect?),
               {:ok, children, seen} <-
                 requirements(
                   config.deps,
                   child,
                   deadline,
                   inspect?,
                   MapSet.put(seen, key),
                   names
                 ) do
            {:cont, {:ok, children, seen}}
          else
            _ -> {:halt, :unknown}
          end
        end
      end
    end)
  end

  def required_packages(names, lock), do: packages(names, lock, MapSet.new()) |> MapSet.to_list()

  defp packages([], _lock, seen), do: seen

  defp packages([name | rest], lock, seen) do
    if MapSet.member?(seen, name) do
      packages(rest, lock, seen)
    else
      # Hex lock entries expose their dependency list. An optional dependency
      # is active only if selected elsewhere in the resolved lock.
      children =
        case lock[name] do
          {:hex, _, _, _, _, _, deps, _} when is_list(deps) ->
            for {app, _, opts} <- deps,
                not Keyword.get(opts, :optional, false) or Map.has_key?(lock, to_string(app)),
                do: to_string(app)

          _ ->
            []
        end

      packages(children ++ rest, lock, MapSet.put(seen, name))
    end
  end

  defp configuration(root, command, deadline, inspect? \\ true) do
    case literal_configuration(root, command) do
      {:ok, config} ->
        {:ok, config}

      :unknown when not inspect? ->
        :unknown

      :unknown ->
        remaining = deadline - System.monotonic_time(:millisecond)
        if remaining > 0, do: inspect_project(root, command, deadline), else: :unknown
    end
  end

  # A scheduling hint, not evidence. Do not start an extra VM merely to
  # decide whether stages may overlap. If the alias set is not statically
  # established, the stage must be fenced until actual discovery.
  def literal_aliases(root), do: declared_aliases(root)

  # A conventional project/0 may have dynamic values but a fixed keyword
  # shape. Alias keys alone can be read without evaluating those values.
  # Computed project/alias lists or other top-level executable forms remain
  # unknown and receive a stage fence.
  defp declared_aliases(root) do
    with {:ok, fields, forms} <- fixed_project(root),
         {:ok, aliases} <- fixed_aliases(Keyword.get(fields, :aliases, []), forms),
         true <- Keyword.keyword?(aliases),
         true <- Keyword.keys(aliases) == Enum.uniq(Keyword.keys(aliases)) do
      Enum.map(Keyword.keys(aliases), &to_string/1)
    else
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  defp fixed_project(root) do
    with {:ok, source} <- File.read(Path.join(root, "mix.exs")),
         {:ok,
          {:defmodule, _, [{:__aliases__, _, name}, [do: {:__block__, _, [use_mix | forms]}]]}}
         when is_list(name) <-
           Code.string_to_quoted(source, emit_warnings: false),
         {:use, _, [{:__aliases__, _, [:Mix, :Project]}]} <- use_mix,
         true <- Enum.all?(name, &is_atom/1),
         true <- Enum.all?(forms, &declaration_form?/1),
         {:ok, fields} <- fixed_definition(forms, :project, [:def]),
         true <- Keyword.keyword?(fields),
         true <- Keyword.keys(fields) == Enum.uniq(Keyword.keys(fields)) do
      {:ok, fields, forms}
    else
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  defp declaration_form?({kind, _, _}) when kind in [:def, :defp, :@, :alias], do: true
  defp declaration_form?(_), do: false

  defp fixed_definition(forms, name, kinds) do
    definitions =
      Enum.filter(forms, fn
        {kind, _, [{^name, _, _}, _]} -> kind in kinds
        {kind, _, [{:when, _, [{^name, _, _} | _]}, _]} -> kind in kinds
        _ -> false
      end)

    case definitions do
      [{_, _, [{^name, _, args}, [do: value]]}] when args in [nil, []] -> {:ok, value}
      _ -> :unknown
    end
  end

  defp fixed_aliases({:aliases, _, args}, forms) when args in [nil, []],
    do: fixed_definition(forms, :aliases, [:def, :defp])

  defp fixed_aliases(aliases, _forms) when is_list(aliases), do: {:ok, aliases}
  defp fixed_aliases(_, _), do: :unknown

  def deadline(:infinity), do: System.monotonic_time(:millisecond) + @inspection_timeout

  def deadline(timeout) when is_integer(timeout) and timeout > 0,
    do: System.monotonic_time(:millisecond) + min(timeout, @inspection_timeout)

  def deadline(_), do: raise(ArgumentError, "timeout must be a positive integer or :infinity")

  def expired?(deadline), do: System.monotonic_time(:millisecond) >= deadline

  defp literal_configuration(root, command) do
    with {:ok, source} <- File.read(Path.join(root, "mix.exs")),
         {:ok, {:defmodule, _, [{:__aliases__, _, name}, [do: body]]}} when is_list(name) <-
           Code.string_to_quoted(source, emit_warnings: false),
         true <- Enum.all?(name, &is_atom/1),
         {:ok, config} <- literal_project(body, command) do
      {:ok, normalize_config(config, root, command)}
    else
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  # Accept common data-only helpers and module attributes without evaluating
  # code. Anything outside this small grammar still uses isolated discovery.
  defp literal_project({:__block__, _, [use_mix | forms]}, command) do
    with {:use, _, [{:__aliases__, _, [:Mix, :Project]}]} <- use_mix,
         {:ok, functions, _attrs} <- literal_forms(forms, %{}, %{}),
         %{project: {:def, body, attrs}} <- functions do
      # Validate every definition, not only project/0: compile-time hooks and
      # nonliteral bodies cannot silently be ignored by this fast path.
      context = %{
        env: effective(command, "MIX_ENV") || "dev",
        target: effective(command, "MIX_TARGET") || "host"
      }

      Enum.each(functions, fn {name, {_, value, bindings}} ->
        project_value(value, {bindings, context}, functions, MapSet.new([name]))
      end)

      fields = project_value(body, {attrs, context}, functions, MapSet.new([:project]))

      if Keyword.keyword?(fields) and Keyword.keys(fields) == Enum.uniq(Keyword.keys(fields)),
        do: {:ok, fields},
        else: :unknown
    else
      _ -> :unknown
    end
  end

  defp literal_project(_, _), do: :unknown

  defp literal_forms([], functions, attrs), do: {:ok, functions, attrs}

  defp literal_forms([{:@, _, [{name, _, [value]}]} | rest], functions, attrs)
       when name in [:version, :app, :moduledoc, :doc, :shortdoc, :lockfile, :deps_path] do
    literal_forms(rest, functions, Map.put(attrs, name, literal(value)))
  end

  defp literal_forms([{kind, _, [{name, _, args}, [do: value]]} | rest], functions, attrs)
       when kind in [:def, :defp] and is_atom(name) and args in [nil, []] do
    if Map.has_key?(functions, name) or
         name in [:__info__, :__before_compile__, :__after_compile__],
       do: :unknown,
       else: literal_forms(rest, Map.put(functions, name, {kind, value, attrs}), attrs)
  end

  defp literal_forms(_, _, _), do: :unknown

  defp project_value({:@, _, [{name, _, args}]}, {attrs, _context}, _functions, _seen)
       when args in [nil, []], do: Map.fetch!(attrs, name)

  # The generated Mix project uses this pure environment comparison for
  # start_permanent. Compare against the child's environment without running
  # Mix code or creating atoms from arbitrary environment strings.
  defp project_value(
         {:==, _, [{{:., _, [{:__aliases__, _, [:Mix]}, key]}, _, []}, expected]},
         {_attrs, context},
         _functions,
         _seen
       )
       when key in [:env, :target] and is_atom(expected),
       do: context[key] == Atom.to_string(expected)

  defp project_value({:%{}, _, entries}, bindings, functions, seen) do
    Map.new(entries, fn {key, value} ->
      {project_value(key, bindings, functions, seen),
       project_value(value, bindings, functions, seen)}
    end)
  end

  defp project_value({:{}, _, entries}, bindings, functions, seen),
    do: entries |> Enum.map(&project_value(&1, bindings, functions, seen)) |> List.to_tuple()

  defp project_value({name, _, args}, {_attrs, context}, functions, seen)
       when is_atom(name) and args in [nil, []] do
    if MapSet.member?(seen, name), do: raise(ArgumentError, "recursive project helper")
    {_, body, attrs} = Map.fetch!(functions, name)
    project_value(body, {attrs, context}, functions, MapSet.put(seen, name))
  end

  defp project_value({a, b}, bindings, functions, seen),
    do: {project_value(a, bindings, functions, seen), project_value(b, bindings, functions, seen)}

  defp project_value(values, bindings, functions, seen) when is_list(values),
    do: Enum.map(values, &project_value(&1, bindings, functions, seen))

  defp project_value(value, _bindings, _functions, _seen), do: literal(value)

  defp normalize_config(config, root, command) do
    env = effective(command, "MIX_ENV") || "dev"
    target = effective(command, "MIX_TARGET") || "host"

    %{
      deps:
        config
        |> Keyword.get(:deps, [])
        |> Enum.map(&normalize_dep/1)
        |> Enum.filter(fn {_app, _requirement, opts} ->
          active?(opts[:only], env) and active?(opts[:targets], target)
        end)
        |> Enum.map(&dep_entry(&1, root)),
      deps_path: deps_path(root, command, Keyword.get(config, :deps_path, "deps")),
      lockfile: Path.expand(Keyword.get(config, :lockfile, "mix.lock"), root),
      aliases: config |> Keyword.get(:aliases, []) |> Keyword.keys() |> Enum.map(&to_string/1)
    }
  end

  defp normalize_dep({app, opts}) when is_list(opts), do: {app, nil, opts}
  defp normalize_dep({app, req}), do: {app, req, []}
  defp normalize_dep({app, req, opts}), do: {app, req, opts}

  defp dep_entry({app, requirement, opts}, root) do
    %{
      app: to_string(app),
      path: if(opts[:path], do: Path.expand(to_string(opts[:path]), root)),
      env: to_string(opts[:env] || :prod),
      declaration: inspect({app, requirement, opts}, limit: :infinity, printable_limit: :infinity)
    }
  end

  defp active?(nil, _), do: true
  defp active?(values, value), do: Enum.any?(List.wrap(values), &(to_string(&1) == value))

  defp deps_path(root, command, default),
    do: Path.expand(effective(command, "MIX_DEPS_PATH") || default, root)

  defp effective(command, name) do
    case List.keyfind(command.env, name, 0) do
      {^name, value} -> value
      nil -> System.get_env(name)
    end
  end

  # Only literal terms are accepted from lockfiles. No Code.eval_string,
  # arbitrary remote calls or atom-based protocol decoding in the parent.
  def read_lock(path) do
    case File.read(path) do
      {:ok, contents} ->
        with {:ok, ast} <- Code.string_to_quoted(contents, emit_warnings: false),
             map when is_map(map) <- literal(ast) do
          {:ok, Map.new(map, fn {key, value} -> {to_string(key), value} end)}
        else
          _ -> :unknown
        end

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, _} ->
        :unknown
    end
  rescue
    _ -> :unknown
  end

  defp literal({:%{}, _, entries}),
    do: Map.new(entries, fn {k, v} -> {literal(k), literal(v)} end)

  defp literal({:{}, _, entries}), do: entries |> Enum.map(&literal/1) |> List.to_tuple()
  defp literal({a, b}), do: {literal(a), literal(b)}
  defp literal(values) when is_list(values), do: Enum.map(values, &literal/1)
  defp literal(value) when is_atom(value) or is_binary(value) or is_number(value), do: value
  defp literal(_), do: raise(ArgumentError, "nonliteral Mix configuration")

  # A single response file, a plain JSON record, and no retained VM or shared
  # inspector cache. Arbitrary Mix configuration is trusted project code, but
  # its Mix stack, modules, application env and persistent terms stay isolated.
  @inspect_project ~S"""
  [response, milliseconds, response_limit | task_args] = System.argv()
  System.argv(task_args)
  # The parent also has a monotonic deadline. This local watchdog prevents
  # normal BEAM code from continuing indefinitely if the parent closes its
  # port or dies. It is not containment of arbitrary native code or children.
  milliseconds = String.to_integer(milliseconds)
  spawn(fn ->
    receive do
    after
      milliseconds -> System.halt(124)
    end
  end)
  Mix.start()
  Mix.env(String.to_atom(System.get_env("MIX_ENV") || "dev"))
  Mix.target(String.to_atom(System.get_env("MIX_TARGET") || "host"))
  active = fn values, actual ->
    is_nil(values) or actual in Enum.map(List.wrap(values), &to_string/1)
  end
  Mix.Project.in_project(:blitz_discovery, File.cwd!(), fn _ ->
    config = Mix.Project.config()
    root = File.cwd!()
    deps =
      for dep <- Keyword.get(config, :deps, []),
          {app, req, opts} = (case dep do
            {app, opts} when is_list(opts) -> {app, nil, opts}
            {app, req} -> {app, req, []}
            {app, req, opts} -> {app, req, opts}
          end),
          active.(opts[:only], to_string(Mix.env())),
          active.(opts[:targets], to_string(Mix.target())) do
        %{
          app: to_string(app),
          path: if(opts[:path], do: Path.expand(to_string(opts[:path]), root)),
          env: to_string(opts[:env] || :prod),
          declaration: inspect({app, req, opts}, limit: :infinity, printable_limit: :infinity)
        }
      end
    data = %{
      deps: deps,
      deps_path: Mix.Project.deps_path(),
      lockfile: Path.expand(Keyword.get(config, :lockfile, "mix.lock"), root),
      aliases: config |> Keyword.get(:aliases, []) |> Keyword.keys() |> Enum.map(&to_string/1)
    }
    encoded = JSON.encode!(data)
    if byte_size(encoded) > String.to_integer(response_limit), do: System.halt(2)
    File.write!(response, encoded, [:exclusive])
  end)
  """

  defp inspect_project(root, command, deadline) do
    executable = ProcessExecution.resolve_executable("elixir", %{command | cd: root})

    tmp =
      Path.join(
        System.tmp_dir!(),
        "blitz-" <> Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      )

    File.mkdir!(tmp)
    response = Path.join(tmp, "response.json")

    try do
      with path when is_binary(path) <- executable,
           :ok <- run_inspection(path, root, command, response, deadline),
           {:ok, %{type: :regular, size: size}} when size <= @max_response_bytes <-
             File.stat(response),
           {:ok, bytes} when byte_size(bytes) <= @max_response_bytes <- File.read(response),
           {:ok,
            %{
              "deps" => deps,
              "deps_path" => deps_path,
              "lockfile" => lockfile,
              "aliases" => aliases
            }}
           when is_list(deps) and is_binary(deps_path) and
                  is_binary(lockfile) and is_list(aliases) <- JSON.decode(bytes) do
        {:ok,
         %{
           deps:
             Enum.map(deps, fn %{
                                 "app" => app,
                                 "path" => path,
                                 "env" => env,
                                 "declaration" => declaration
                               }
                               when is_binary(app) and (is_nil(path) or is_binary(path)) and
                                      is_binary(env) and is_binary(declaration) ->
               %{app: app, path: path, env: env, declaration: declaration}
             end),
           deps_path: deps_path,
           lockfile: lockfile,
           aliases: Enum.map(aliases, fn name when is_binary(name) -> name end)
         }}
      else
        _ -> :unknown
      end
    after
      File.rm_rf!(tmp)
    end
  end

  defp run_inspection(executable, root, command, response, deadline) do
    env =
      Enum.map(command.env, fn {key, value} ->
        {to_charlist(key), if(is_nil(value), do: false, else: to_charlist(value))}
      end)

    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      port =
        Port.open({:spawn_executable, executable}, [
          :binary,
          :exit_status,
          :use_stdio,
          :in,
          :stderr_to_stdout,
          {:args,
           [
             "-e",
             @inspect_project,
             "--",
             response,
             Integer.to_string(remaining),
             Integer.to_string(@max_response_bytes) | command.args
           ]},
          {:cd, root},
          {:env, env}
        ])

      try do
        await_inspection(port, deadline, 0)
      after
        close_inspection(port)
      end
    else
      :unknown
    end
  end

  defp await_inspection(port, deadline, bytes) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 or bytes > @max_inspection_output do
      :unknown
    else
      receive do
        {^port, {:data, data}} -> await_inspection(port, deadline, bytes + byte_size(data))
        {^port, {:exit_status, 0}} -> :ok
        {^port, {:exit_status, _}} -> :unknown
      after
        remaining -> :unknown
      end
    end
  end

  defp close_inspection(port) do
    if Port.info(port), do: Port.close(port)
    # Discard only messages belonging to this port. Do not consume caller,
    # scheduler or unrelated task messages.
    drain_inspection(port)
  rescue
    ArgumentError -> drain_inspection(port)
  end

  defp drain_inspection(port) do
    receive do
      {^port, {:data, _}} -> drain_inspection(port)
      {^port, {:exit_status, _}} -> drain_inspection(port)
    after
      0 -> :ok
    end
  end
end
