#!/usr/bin/env bash
set -euo pipefail
repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd -- "$repo_root"
baseline=''
repeats=3
output="$repo_root/.blitz/bench/sweep.ndjson"

while (($#)); do
  case "$1" in
    --baseline|--repeats|--output)
      [[ $# -ge 2 && -n "$2" ]] || { echo "$1 needs a value" >&2; exit 2; }
      case "$1" in
        --baseline) baseline="$2" ;;
        --repeats) repeats="$2" ;;
        --output) output="$2" ;;
      esac
      shift 2 ;;
    *) echo "Unknown sweep option: $1" >&2; exit 2 ;;
  esac
done

[[ "$repeats" =~ ^[1-9][0-9]*$ ]] || { echo '--repeats must be positive' >&2; exit 2; }
mix compile --warnings-as-errors
capacity=$(mix run --no-start -e 'IO.puts(max(1, div(Blitz.Resources.detect([]).cpu_millicpus, 1000)))' | tail -n 1)
[[ "$capacity" =~ ^[1-9][0-9]*$ ]] || { echo 'could not detect whole-CPU sweep limit' >&2; exit 1; }

scenarios=(cpu io heterogeneous memory workspace-cold workspace-warm workspace-dirty workspace-force)
for scenario in "${scenarios[@]}"; do
  if [[ -n "$baseline" ]]; then
    mix run bench/run.exs -- --mode baseline --baseline "$baseline" --scenario "$scenario" --repeats "$repeats" --output "$output"
  fi
  for mode in nominal elastic strict-memory; do
    mix run bench/run.exs -- --mode "$mode" --scenario "$scenario" --repeats "$repeats" --output "$output"
  done
  cpu=1
  while ((cpu <= capacity)); do
    mix run bench/run.exs -- --mode fixed --cpu "$cpu" --scenario "$scenario" --repeats "$repeats" --output "$output"
    cpu=$((cpu * 2))
  done
  if ((capacity > 1 && (capacity & (capacity - 1)) != 0)); then
    mix run bench/run.exs -- --mode fixed --cpu "$capacity" --scenario "$scenario" --repeats "$repeats" --output "$output"
  fi
done

mix run bench/run.exs -- --scenario matrix --output "${output%.ndjson}-synthetic.ndjson"
mix run bench/compare.exs -- "$output"
