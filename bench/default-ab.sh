#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
base=42394bd21764d507253a57b7815bc6df2a547053
smoke=false
case "$#:${1-}" in
  0:) ;;
  1:--smoke) smoke=true ;;
  *) echo 'Usage: bash bench/default-ab.sh [--smoke]' >&2; exit 2 ;;
esac
if ! $smoke && [[ -n $(git status --porcelain) ]]; then
  echo 'Commit candidate changes first.' >&2
  exit 1
fi
git cat-file -e "$base^{commit}"
revision=$(git rev-parse HEAD)
kind=default-ab
if $smoke; then kind=default-smoke; fi
log="$root/.blitz/bench/$kind-$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir -p "$log"
printf 'Results and logs: %s\n' "$log"
owned=$(mktemp -d "${TMPDIR:-/tmp}/blitz-ab.XXXXXXXX")
old="$owned/baseline"
finish() {
  local rc=$?
  set +e
  if [[ -d "$old" ]]; then git worktree remove --force "$old" || rc=1; fi
  rm -rf -- "$owned"
  printf 'Driver exit: %s\nResults and logs: %s\n' "$rc" "$log"
  exit "$rc"
}
trap finish EXIT
printf '%s\n' "$revision" "$base" > "$log/revisions.txt"
git status --porcelain > "$log/checkout-status.txt"
git worktree add --detach "$old" "$base"
(cd "$old" && mix deps.get && git diff --exit-code -- mix.lock && mix compile --warnings-as-errors) 2>&1 | tee "$log/baseline-setup.log"
{
  elixir --version
  mix --version
  uname -a
  if [[ -r /proc/self/status ]]; then grep Cpus_allowed_list /proc/self/status; fi
} | tee "$log/toolchain.txt"
run_arm() {
  local arm=$1 scenario=$2 pair=$3
  local args=(--mode "$arm" --scenario "workspace-$scenario" --estimates defaults --repeats 1 --pair "$pair" --fixture-dir "$owned/fixture" --output "$log/results.ndjson")
  if [[ $arm == baseline ]]; then args+=(--baseline "$old"); fi
  mix run bench/run.exs -- "${args[@]}" 2>&1 | tee "$log/$scenario-$pair-$arm.log"
}
if $smoke; then
  for scenario in cold warm; do
    run_arm baseline "$scenario" 1
    run_arm nominal "$scenario" 1
  done
  mix run bench/compare.exs -- --paired-smoke "$log/results.ndjson" | tee "$log/comparison.txt"
else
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
  [[ -z $(git status --porcelain) ]]
fi
[[ $(git rev-parse HEAD) == "$revision" ]]
printf 'Results and logs: %s\n' "$log"
