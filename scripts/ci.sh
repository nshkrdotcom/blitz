#!/usr/bin/env bash
# Execute in the checkout with the desired, already installed asdf toolchain.
set -euo pipefail
asdf current
elixir --version
mix format --check-formatted
mix compile --warnings-as-errors
MIX_ENV=test mix compile --warnings-as-errors
mix test --warnings-as-errors --include slow
mix credo --strict
mix dialyzer
mix docs --warnings-as-errors
mix run --no-start examples/raw.exs
mix hex.build
