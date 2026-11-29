for file <- [
      "fixture_helper",
      "command_gate_helper",
      "runner_fixture_helper",
      "observation_fixture_helper",
      "dependency_fixture_helper",
      "state_fixture_helper",
      "workspace_fixture_helper",
      "acquisition_fixture_helper"
    ] do
  Code.require_file("support/#{file}.exs", __DIR__)
end

ExUnit.start(max_cases: min(6, System.schedulers_online()))
