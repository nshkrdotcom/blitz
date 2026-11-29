Code.require_file("support/command_gate_helper.exs", __DIR__)
ExUnit.start(max_cases: min(6, System.schedulers_online()))
