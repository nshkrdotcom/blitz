defmodule Blitz.EnvironmentTest do
  use ExUnit.Case, async: true
  alias Blitz.Command
  alias Blitz.MixWorkspace.Environment

  test "identity selects relevant inherited, declared and explicitly unset keys" do
    command = Command.new(id: "env", command: "sh", env: [{"UNSET", nil}, {"EXPLICIT", "set"}])

    env = %{
      "PATH" => "/bin",
      "MIX_ENV" => "test",
      "UNSET" => "old",
      "DATABASE_URL" => "db",
      "NOISE" => "one"
    }

    opts = [inherited_env: env, env_keys: ["DATABASE_URL"], explicit_env_keys: ["ORIGINAL"]]
    selected = Environment.selected(command, opts) |> Map.new()
    assert selected["MIX_ENV"] == {:present, "test"}
    assert selected["DATABASE_URL"] == {:present, "db"}
    assert selected["UNSET"] == :absent
    assert selected["ORIGINAL"] == :absent
    assert selected["EXPLICIT"] == {:present, "set"}
    refute Map.has_key?(selected, "NOISE")
    assert Environment.effective(command, opts)["NOISE"] == "one"

    assert Environment.selected(
             command,
             Keyword.put(opts, :inherited_env, Map.put(env, "NOISE", "two"))
           ) == Enum.sort(Map.to_list(selected))
  end
end
