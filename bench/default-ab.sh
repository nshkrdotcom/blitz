#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
base=42394bd21764d507253a57b7815bc6df2a547053
[[ -z $(git status --porcelain) ]] || { echo 'Commit candidate changes first.' >&2; exit 1; }
git cat-file -e "$base^{commit}"
revision=$(git rev-parse HEAD)
log="$root/.blitz/bench/default-ab-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir -p "$log"
owned=$(mktemp -d "${TMPDIR:-/tmp}/blitz-ab.XXXXXXXX")
old="$owned/baseline"
trap 'if [[ -d "$old" ]]; then git worktree remove --force "$old"; fi; rm -rf -- "$owned"' EXIT
printf '%s\n' "$revision" "$base" > "$log/revisions.txt"
git worktree add --detach "$old" "$base"
(cd "$old" && mix deps.get && mix compile --warnings-as-errors) 2>&1 | tee "$log/baseline-setup.log"
elixir --version | tee "$log/toolchain.txt"
printf 'Output: %s\n' "$log"
run_arm() {
  local arm=$1 scenario=$2 pair=$3
  local args=(--mode "$arm" --scenario "workspace-$scenario" --estimates defaults --repeats 1 --fixture-dir "$owned/fixture" --output "$log/results.ndjson")
  if [[ $arm == baseline ]]; then args+=(--baseline "$old"); fi
  mix run bench/run.exs -- "${args[@]}" 2>&1 | tee "$log/$scenario-$pair-$arm.log"
}
for scenario in force cold warm dirty; do
  for pair in 1 2 3; do
    if ((pair % 2)); then
      run_arm baseline "$scenario" "$pair"
      run_arm nominal "$scenario" "$pair"
    else
      run_arm nominal "$scenario" "$pair"
      run_arm baseline "$scenario" "$pair"
    fi
  done
done
mix run bench/compare.exs -- --paired "$log/results.ndjson" | tee "$log/comparison.txt"
for scenario in force cold warm dirty; do
  mix run bench/run.exs -- --mode nominal --scenario "workspace-$scenario" --estimates defaults --diagnostics trace --repeats 1 --fixture-dir "$owned/fixture" --output "$log/diagnostics.ndjson" 2>&1 | tee "$log/trace-$scenario.log"
done
mix run bench/scaling.exs -- "$owned/scaling" | tee "$log/scaling.txt"
[[ $(git rev-parse HEAD) == "$revision" && -z $(git status --porcelain) ]]
printf 'Results and logs: %s\n' "$log"
