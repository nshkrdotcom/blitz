# Fixed child bootstrap. Load only the inspector module from the build, not
# the parent application's code path. A different runtime compiles the same
# source in its own VM rather than loading foreign bytecode.
response =
  case System.argv() do
    ["--", path] -> path
    [path] -> path
    _args -> raise ArgumentError, "expected response path"
  end

request = response |> Kernel.<>(".request") |> File.read!() |> JSON.decode!()

runtime = %{
  "elixir" => System.version(),
  "otp" => System.otp_release(),
  "erts" => to_string(:erlang.system_info(:version))
}

module = Blitz.MixWorkspace.IsolatedInspector

if request["inspector_runtime"] == runtime do
  beam = response <> ".beam"
  {:module, ^module} = :code.load_binary(module, String.to_charlist(beam), File.read!(beam))
else
  Code.require_file(Path.join(__DIR__, "isolated_inspector.ex"))
end

module.main(response, request)
