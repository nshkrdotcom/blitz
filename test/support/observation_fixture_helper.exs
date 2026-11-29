defmodule Blitz.TestSupport.ObservationFixture do
  @moduledoc false

  alias Blitz.MixWorkspace.MixInspector
  alias Blitz.TestState.{FileFingerprint, Hash}

  # A declared graph, not a parser for mix.exs. Only policy/identity tests use
  # this boundary. Real inspection tests independently exercise Mix, lock AST,
  # dynamic configuration, resolved materialization, and evidence publication.
  def inspector(root, graph) do
    {:ok, root} = FileFingerprint.canonical_root(root)
    graph = Map.new(graph, fn {project, deps} -> {Path.expand(project, root), deps} end)

    fn command, options ->
      project = command.cd
      declarations = Enum.map(Map.fetch!(graph, project), &declaration(root, &1))
      response = observation(project, command, options, declarations)

      # Keep synthetic observations at the same structural protocol boundary.
      {:ok, decoded} = MixInspector.decode_response(JSON.encode!(response), project)
      {:ok, Map.put(decoded, "toolchain_identity", Hash.hash("fixture-toolchain", :static))}
    end
  end

  def provider do
    # Policy assertions cannot depend on a transient host-memory sample.
    %{
      detect: fn _ceilings ->
        %{
          cpu_millicpus: 2000,
          initial_sample: %{status: :ok, headroom_mib: 2048},
          usable_physical_memory_mib: 2048
        }
      end
    }
  end

  defp observation(project, command, options, declarations) do
    env = Map.new(command.env)
    lockfile = Path.join(project, "mix.lock")
    resolution = Keyword.get(options, :resolution_lockfile, lockfile)

    %{
      "schema" => "blitz-mix-inspection-v2",
      "status" => "ok",
      "context" => %{"env" => env["MIX_ENV"], "target" => env["MIX_TARGET"] || "host"},
      "toolchain" => %{"elixir" => "fixture", "otp" => "fixture", "erts" => "fixture"},
      "paths" => paths(project, env),
      "declarations" => declarations,
      "lock" => lock(lockfile),
      "resolution_lockfile" => resolution,
      "resolution_lock" => lock(resolution),
      "aliases" => [],
      "opaque_tasks" => [],
      "semantic_config" => %{"common" => nil},
      "materialization" => %{
        "status" => "ok",
        "required" =>
          Enum.map(declarations, fn declaration ->
            declaration |> Map.take(["app", "path", "kind"]) |> Map.put("locked", true)
          end),
        "path_dependencies" => []
      }
    }
  end

  defp declaration(root, path) do
    path = Path.expand(path, root)

    %{
      "app" => Path.basename(path),
      "kind" => "path",
      "path" => path,
      "requirement" => nil,
      "options" => [],
      "env" => "prod",
      "system_env" => [],
      "only" => nil,
      "targets" => nil,
      "optional" => false,
      "override" => false,
      "lock" => nil
    }
  end

  # These fixtures explicitly have empty locks; byte changes remain inputs.
  # Malformed and populated lock tests always use the actual child inspector.
  defp lock(path) do
    case File.read(path) do
      {:ok, bytes} -> %{"status" => "ok", "entries" => %{}, "digest" => Hash.bytes(bytes)}
      {:error, :enoent} -> %{"status" => "missing", "entries" => %{}, "digest" => nil}
    end
  end

  defp paths(root, env) do
    deps = env["MIX_DEPS_PATH"] || Path.join(root, "deps")
    build = env["MIX_BUILD_PATH"] || Path.join(root, "_build")

    %{
      "root" => root,
      "mix" => Path.join(root, "mix.exs"),
      "lock" => Path.join(root, "mix.lock"),
      "deps" => deps,
      "build" => build,
      "source" => Enum.map(["lib", "src", "priv"], &Path.join(root, &1)),
      "test" => [Path.join(root, "test")],
      "config" => [Path.join(root, "config/config.exs"), Path.join(root, "config")],
      "docs" => Enum.map(["docs", "guides"], &Path.join(root, &1)),
      "docs_inputs" => [],
      "format_patterns" => [],
      "credo_patterns" => [],
      "outputs" => [deps, build, Path.join(root, "doc")]
    }
  end
end
