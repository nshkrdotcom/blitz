#!/usr/bin/env bash
set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd -- "$repo_root"
log_dir="$repo_root/.blitz/ci/$(date -u +%Y%m%dT%H%M%SZ)-$$"
release_check=true

while (($#)); do
  case "$1" in
    --release-check) release_check=true; shift ;;
    --no-package) release_check=false; shift ;;
    --log-dir)
      [[ $# -ge 2 && -n "$2" ]] || { echo '--log-dir needs a path' >&2; exit 2; }
      log_dir="$2"; shift 2 ;;
    *) echo "Unknown CI option: $1" >&2; exit 2 ;;
  esac
done

mkdir -p -- "$log_dir"
log_dir=$(cd -- "$log_dir" && pwd)
printf 'step\tstatus\tlog\tcommand\n' > "$log_dir/status.tsv"
step=0

run() {
  step=$((step + 1))
  local log_path="$log_dir/$(printf '%02d' "$step").log"
  printf '\n[%02d] ' "$step"
  printf '%q ' "$@"
  printf '\n'
  set +e
  "$@" 2>&1 | tee "$log_path"
  local status=${PIPESTATUS[0]}
  set -e
  printf '%s\t%s\t%s\t' "$step" "$status" "$log_path" >> "$log_dir/status.tsv"
  printf '%q ' "$@" >> "$log_dir/status.tsv"
  printf '\n' >> "$log_dir/status.tsv"
  if [[ $status -ne 0 ]]; then
    printf 'FAILED (status %s). Logs: %s\n' "$status" "$log_dir" >&2
    return "$status"
  fi
}

run elixir --version
run mix --version
run mix deps.get
run mix format --check-formatted
run mix compile --warnings-as-errors
run env MIX_ENV=test mix compile --warnings-as-errors
run mix test --warnings-as-errors
run mix credo --strict
run mix dialyzer
run mix docs --warnings-as-errors
run bash scripts/smoke_examples.sh

if [[ "$release_check" == true ]]; then
  run mix hex.build
  run elixir scripts/check_package.exs blitz-0.6.0.tar
fi

run git diff --check
printf '\nAll requested local CI checks passed. Logs: %s\n' "$log_dir"
