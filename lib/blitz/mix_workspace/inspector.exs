# Fixed reusable child bootstrap. Only the compiled inspector is loaded
# from Blitz; a different runtime compiles the same source in its own VM.
directory =
  case System.argv() do
    ["--", path] -> path
    [path] -> path
    _args -> raise ArgumentError, "expected session directory"
  end

runtime = %{
  "elixir" => System.version(),
  "otp" => System.otp_release(),
  "erts" => to_string(:erlang.system_info(:version))
}

module = Blitz.MixWorkspace.IsolatedInspector

if directory |> Path.join("runtime.json") |> File.read!() |> JSON.decode!() == runtime do
  beam = Path.join(directory, "inspector.beam")
  {:module, ^module} = :code.load_binary(module, String.to_charlist(beam), File.read!(beam))
else
  Code.require_file(Path.join(__DIR__, "isolated_inspector.ex"))
end

module.serve(directory)
