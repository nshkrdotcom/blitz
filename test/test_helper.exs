for file <- [
      "fixture",
      "command_gate_helper",
      "runner_fixture",
      "observation_fixture",
      "dependency_fixture",
      "state_fixture",
      "workspace_fixture",
      "acquisition_fixture"
    ] do
  Code.require_file("support/#{file}.exs", __DIR__)
end

ExUnit.start(max_cases: min(6, System.schedulers_online()))
