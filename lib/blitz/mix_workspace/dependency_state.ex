defmodule Blitz.MixWorkspace.DependencyState do
  @moduledoc false

  alias Blitz.{Command, ProcessExecution}

  # A small literal fast path for conventional, self-contained Mix projects.
  # Never execute project code in the coordinator VM. Anything beyond this
  # restricted syntax is evaluated in a fresh child with the command's env.
  def observe(root, command) do
    with {:ok, config} <- configuration(root, command),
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

  # The ordinary workspace path retains cheap, automatic acquisition. This
  # check is intentionally not a full Mix configuration inspection.
  def needs_acquisition?(%Command{} = command) do
    root = command.cd || File.cwd!()
    config = literal_configuration(root, command)

    {lockfile, deps_path, required} =
      case config do
        {:ok, data} ->
          {data.lockfile, data.deps_path,
           literal_requirements(
             data.deps,
             command,
             MapSet.new([Blitz.MixWorkspace.canonical_path(root)])
           )}

        :unknown ->
          {Path.join(root, "mix.lock"), deps_path(root, command, "deps"), :locked}
      end

    if File.exists?(lockfile) do
      case read_lock(lockfile) do
        {:ok, lock} ->
          names =
            if required == :locked, do: Map.keys(lock), else: required_packages(required, lock)

          not File.dir?(deps_path) or
            Enum.any?(
              names,
              &(not Map.has_key?(lock, &1) or not File.dir?(Path.join(deps_path, &1)))
            )

        :unknown ->
          true
      end
    else
      is_list(required) and required != []
    end
  rescue
    _error in [ArgumentError, File.Error, FunctionClauseError] -> true
  end

  defp literal_requirements(deps, command, visited) do
    Enum.reduce_while(deps, [], fn dep, names ->
      cond do
        is_nil(dep.path) ->
          {:cont, [dep.app | names]}

        MapSet.member?(visited, Blitz.MixWorkspace.canonical_path(dep.path)) ->
          {:cont, names}

        true ->
          env =
            Command.normalize_env([
              {"MIX_ENV", dep.env} | List.keydelete(command.env, "MIX_ENV", 0)
            ])

          case literal_configuration(dep.path, %{command | env: env, cd: dep.path}) do
            {:ok, config} ->
              case literal_requirements(
                     config.deps,
                     %{command | env: env, cd: dep.path},
                     MapSet.put(visited, Blitz.MixWorkspace.canonical_path(dep.path))
                   ) do
                :locked -> {:halt, :locked}
                children -> {:cont, children ++ names}
              end

            :unknown ->
              {:halt, :locked}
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

  defp configuration(root, command) do
    case literal_configuration(root, command) do
      {:ok, config} -> {:ok, config}
      :unknown -> inspect_project(root, command)
    end
  end

  defp literal_configuration(root, command) do
    with {:ok, source} <- File.read(Path.join(root, "mix.exs")),
         {:ok, {:defmodule, _, [_, [do: body]]}} <-
           Code.string_to_quoted(source, emit_warnings: false),
         {:ok, config} <- literal_project(body) do
      {:ok, normalize_config(config, root, command)}
    else
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  end

  defp literal_project({:__block__, _, [use_mix, project | rest]}) do
    with {:use, _, [{:__aliases__, _, [:Mix, :Project]}]} <- use_mix,
         {:def, _, [{:project, _, args}, [do: fields]]} when args in [nil, []] <- project,
         true <- Keyword.keyword?(fields),
         true <- Keyword.keys(fields) == Enum.uniq(Keyword.keys(fields)),
         {:ok, fields} <- substitute_deps(fields, rest) do
      {:ok, literal(fields)}
    else
      _ -> :unknown
    end
  end

  defp literal_project(_), do: :unknown

  defp substitute_deps(fields, []), do: {:ok, fields}

  defp substitute_deps(fields, [{kind, _, [{:deps, _, args}, [do: deps]]}])
       when kind in [:def, :defp] and args in [nil, []] do
    case Keyword.fetch(fields, :deps) do
      {:ok, {:deps, _, call_args}} when call_args in [nil, []] ->
        {:ok, Keyword.put(fields, :deps, deps)}

      _ ->
        :unknown
    end
  end

  defp substitute_deps(_, _), do: :unknown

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
  [response] = System.argv()
  System.argv([])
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
    File.write!(response, JSON.encode!(data), [:exclusive])
  end)
  """

  defp inspect_project(root, command) do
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
           {_, 0} <-
             System.cmd(path, ["-e", @inspect_project, "--", response],
               cd: root,
               env: command.env,
               stderr_to_stdout: true,
               into: File.stream!(Path.join(tmp, "inspection.log"))
             ),
           {:ok, %{size: size}} when size <= 8 * 1024 * 1024 <- File.stat(response),
           {:ok, bytes} <- File.read(response),
           {:ok, data} <- JSON.decode(bytes) do
        {:ok,
         %{
           deps:
             Enum.map(data["deps"], fn dep ->
               %{
                 app: dep["app"],
                 path: dep["path"],
                 env: dep["env"],
                 declaration: dep["declaration"]
               }
             end),
           deps_path: data["deps_path"],
           lockfile: data["lockfile"],
           aliases: data["aliases"]
         }}
      else
        _ -> :unknown
      end
    after
      File.rm_rf!(tmp)
    end
  end
end
