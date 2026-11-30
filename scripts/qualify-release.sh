#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
baseline=42394bd21764d507253a57b7815bc6df2a547053
repeats=3
log_root="$root/.blitz/qualification"
fresh=false
checks_only=false

usage() {
  cat <<'HELP'
Usage: bash scripts/qualify-release.sh [--fresh] [--checks-only] [--repeats N] [--log-dir PATH]
Runs native Linux qualification using installed asdf toolchains.
N defaults to 3 and must be at least 3. Matching runs resume passed gates.
--checks-only runs quality suites without benchmark acceptance.
HELP
}

while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --fresh) fresh=true; shift ;;
    --checks-only) checks_only=true; shift ;;
    --repeats|--log-dir)
      [[ $# -ge 2 && -n $2 ]] || { usage >&2; exit 2; }
      if [[ $1 == --repeats ]]; then repeats=$2; else log_root=$2; fi
      shift 2 ;;
    *) usage >&2; exit 2 ;;
  esac
done
[[ $repeats =~ ^([3-9]|[1-9][0-9]+)$ ]] || { echo 'Use at least three repeats.' >&2; exit 2; }

mkdir -p "$log_root"
log_root=$(cd "$log_root" && pwd)
exec 8>"$log_root/lock"
flock -n 8 || { echo "Qualification is already running under $log_root." >&2; exit 1; }
exec 3>&2
live_log="$log_root/live.log"
touch "$live_log"
printf 'Live output: tail -n 40 -F %q\n' "$live_log"
printf '\n=== Qualification started %s ===\n' "$(date -u +%FT%TZ)" >>"$live_log"
step=preflight
log="$log_root/preflight.log"
on_exit() {
  local status=$?
  if ((status)); then
    printf '\nQUALIFICATION FAILED (exit %s)\nGate: %s\nLog: %s\n' "$status" "$step" "$log" |
      tee -a "$live_log" >&3
    if [[ -s $log ]]; then tail -20 "$log" >&3; fi
  fi
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

preflight() {
  [[ $(uname -s) == Linux ]] || { echo 'This qualification command requires Linux.'; return 1; }
  for tool in asdf git flock sha256sum timeout; do
    command -v "$tool" || return
  done
  awk '/^MemAvailable:/ {ok=($2 >= 8*1024*1024)} END {exit !ok}' /proc/meminfo ||
    { echo 'Insufficient available memory (need 8 GiB).' >&2; return 1; }
  df -Pk "$log_root" | awk 'NR==2 {exit !($4 >= 15*1024*1024)}' ||
    { echo 'Insufficient free disk (need 15 GiB).' >&2; return 1; }
  [[ -z $(git status --porcelain --untracked-files=normal) ]] ||
    { echo 'Commit or move local changes before running qualification.'; return 1; }
  if ! $checks_only; then git cat-file -e "$baseline^{commit}" || return; fi
}
preflight 2>&1 | tee "$log" >>"$live_log"

# Resolve installed native toolchains without changing asdf selections.
step=toolchains
log="$log_root/toolchains.log"

latest_installed_otp() {
  asdf list erlang | awk -v major="$1" '
    {sub(/^[[:space:]*]+/, ""); sub(/[[:space:]]+$/, "")}
    $0 ~ ("^" major "(\\.[0-9]+)+$") {print}
  ' | sort -V | tail -n 1
}

otp27=$(latest_installed_otp 27)
otp28=$(latest_installed_otp 28)

[[ -n $otp27 && -n $otp28 ]] ||
  { echo 'Install OTP 27 and 28 with asdf.' >&2; exit 1; }

erlang27=$(asdf where erlang "$otp27")
erlang28=$(asdf where erlang "$otp28")
elixir27=$(asdf where elixir 1.18.4-otp-27)
elixir28=$(asdf where elixir 1.19.5-otp-28)

verify_toolchain() {
  local erl=$1 ex=$2 version=$3 major=$4 patch=$5

  [[ -x $erl/bin/erl && -x $ex/bin/elixir && -x $ex/bin/mix ]]
  [[ $(cat "$erl/releases/$major/OTP_VERSION") == "$patch" ]]

  env -u ERL_FLAGS -u ERL_AFLAGS -u ERL_ZFLAGS -u ELIXIR_ERL_OPTIONS \
    PATH="$ex/bin:$erl/bin:$PATH" timeout -k 5s 30s \
    elixir -e '
      true = System.version() == hd(System.argv())
      true = System.otp_release() == Enum.at(System.argv(), 1)
      IO.puts(System.version() <> " / OTP " <> System.otp_release())
    ' "$version" "$major"
}

{
  printf '%s\n' "$otp27" "$otp28" "$erlang27" "$erlang28" "$elixir27" "$elixir28"
  verify_toolchain "$erlang27" "$elixir27" 1.18.4 27 "$otp27"
  verify_toolchain "$erlang28" "$elixir28" 1.19.5 28 "$otp28"
} 2>&1 | tee "$log" | tee -a "$live_log"

revision=$(git rev-parse HEAD)

fingerprint=$(
  {
    printf '%s\n' "$revision" "$baseline" "$repeats" "$checks_only"
    cat "$log_root/toolchains.log"
    sha256sum "$erlang27/bin/erl" "$erlang28/bin/erl" "$elixir27/bin/elixir" "$elixir28/bin/elixir"
    uname -a
    cat /proc/sys/kernel/random/boot_id
    cat /proc/self/cgroup
    awk '/MemTotal:/ {print}' /proc/meminfo
    awk '/Cpus_allowed_list/ {print}' /proc/self/status
  } | sha256sum | cut -d ' ' -f 1
)
run_dir="$log_root/$fingerprint"
latest="$log_root/$fingerprint.latest"
if $fresh; then
  run_dir=$(mktemp -d "$log_root/$fingerprint.XXXXXXXX")
  basename "$run_dir" >"$latest.tmp"
  mv -- "$latest.tmp" "$latest"
elif [[ -f $latest ]]; then
  name=$(cat "$latest")
  [[ $name =~ ^$fingerprint\.[a-zA-Z0-9]{8}$ ]]
  run_dir="$log_root/$name"
fi
mkdir -p "$run_dir"
printf 'Qualification logs: %s\n' "$run_dir" | tee -a "$live_log"
printf '%s\n' "$revision" > "$run_dir/revision"
mkdir -p "$run_dir/logs" "$run_dir/results" "$run_dir/home27" "$run_dir/home28"

gate() {
  step=$1
  shift
  log="$run_dir/logs/$step.log"
  local pass="$log.passed"
  if [[ -f $pass && -s $log ]] && sha256sum --check --status "$pass"; then
    printf 'PASS (checkpoint) %s\n' "$step" | tee -a "$live_log"
    return
  fi

  rm -f -- "$pass"
  if [[ -f $log ]]; then
    mv -- "$log" "$log.$(date -u +%Y%m%dT%H%M%S%N)"
  fi
  printf 'RUN %s\n' "$step" | tee -a "$live_log"
  {
    printf '%q ' "$@"
    printf '\n'
    "$@"
  } 2>&1 | tee "$log" | tee -a "$live_log"
  sha256sum "$log" >"$pass.tmp"
  mv -- "$pass.tmp" "$pass"
  printf 'PASS %s\n' "$step" | tee -a "$live_log"
}

checkout() {
  local name=$1 ref=$2 target="$run_dir/$1"
  if [[ ! -d $target/.git ]]; then
    local scratch
    scratch=$(mktemp -d "$run_dir/checkout.XXXXXXXX")
    git clone --no-local --no-checkout "$root" "$scratch"
    git -C "$scratch" checkout --detach "$ref"
    mv -T -- "$scratch" "$target"
  fi
  [[ $(git -C "$target" rev-parse HEAD) == "$ref" ]] || return
  [[ -z $(git -C "$target" status --porcelain --untracked-files=normal) ]]
}

native() (
  local pair=$1 work=$2 profile=$3 limit=$4 erl ex home
  shift 4

  if [[ $pair == 27 ]]; then
    erl=$erlang27
    ex=$elixir27
  else
    erl=$erlang28
    ex=$elixir28
  fi

  home="$run_dir/home$pair"
  local -a flags=()

  if [[ $profile == quality ]]; then
    flags=(ERL_FLAGS="+S 4:4 +SDcpu 4:4")
  fi

  cd "$run_dir/$work"

  timeout -k 15s "$limit" env \
    -u ERL_FLAGS -u ERL_AFLAGS -u ERL_ZFLAGS -u ELIXIR_ERL_OPTIONS \
    -u MIX_ENV -u MIX_TARGET -u MIX_BUILD_PATH -u MIX_DEPS_PATH \
    -u MIX_ARCHIVES -u MIX_REBAR3 -u MIX_PATH -u HEX_OFFLINE \
    HOME="$home" MIX_HOME="$home/.mix" HEX_HOME="$home/.hex" \
    PATH="$ex/bin:$erl/bin:$PATH" "${flags[@]}" "$@"
)

step=verify-checkouts
log="$run_dir/logs/$step.log"

{
  checkout otp27 "$revision"
  checkout otp28 "$revision"
  if ! $checks_only; then checkout baseline "$baseline"; fi
} 2>&1 | tee "$log" >>"$live_log"

provision() {
  local pair=$1
  gate "provision-otp$pair" native "$pair" "otp$pair" quality 300s bash -ec '
    elixir --version
    timeout --version || true
    type -P kill
    timeout --kill-after=1s 0 true

    if timeout --kill-after=1s 0.2s sleep 2; then
      echo "Expected timeout did not occur." >&2
      exit 1
    else
      status=$?
      [[ $status == 124 ]] || {
        echo "Unexpected timeout status: $status" >&2
        exit 1
      }
    fi
    mix local.hex --force
    mix local.rebar --force
  '
}

if ! $checks_only; then
  # Stop on a known performance failure before spending time on release suites.
  provision 28
  gate baseline-build native 28 baseline quality 600s bash -ec 'mix deps.get --check-locked && mix compile'
  gate candidate-build native 28 otp28 quality 600s bash -ec 'mix deps.get --check-locked && mix compile --warnings-as-errors'

  benchmark_pair() {
    local scenario=$1
    rm -f -- "$run_dir/results/$scenario.ndjson"
    native 28 otp28 benchmark 1800s bash -ec '
      scenario=$1 repeats=$2 run_dir=$3
      for mode in baseline nominal; do
        mix run bench/run.exs -- --mode "$mode" --scenario "$scenario" \
          --baseline "$run_dir/baseline" --repeats "$repeats" \
          --estimates controlled --fixture-dir "$run_dir/fixtures/$scenario" \
          --output "$run_dir/results/$scenario.ndjson"
      done
      mix run bench/compare.exs -- --point-gate "$run_dir/results/$scenario.ndjson"
    ' bash "$scenario" "$repeats" "$run_dir"
  }

  for scenario in workspace-force workspace-warm workspace-dirty workspace-cold cpu; do
    if [[ ! -s $run_dir/results/$scenario.ndjson ]] ||
      ! sha256sum --check --status "$run_dir/results/$scenario.sha256" 2>/dev/null; then
      rm -f -- "$run_dir/logs/$scenario.log.passed"
    fi
    gate "$scenario" benchmark_pair "$scenario"
    sha256sum "$run_dir/results/$scenario.ndjson" >"$run_dir/results/$scenario.sha256"
  done

  step=benchmark-acceptance
  log="$run_dir/logs/$step.log"
  native 28 otp28 benchmark 1800s bash -ec '
    mix run bench/compare.exs -- --release-gate "$1"/results/*.ndjson
  ' bash "$run_dir" 2>&1 | tee "$log" >>"$live_log"
  printf 'PASS benchmark acceptance\n' | tee -a "$live_log"

fi

# One complete suite per supported toolchain. Additional stress, seed and
# resource-profile experiments belong to focused diagnostics, not routine QC.
for pair in 28 27; do
  provision "$pair"

  gate "release-otp$pair" native "$pair" "otp$pair" quality 3600s \
    bash scripts/ci.sh --release-check --log-dir "$run_dir/logs/ci-otp$pair"

  [[ -z $(git -C "$run_dir/otp$pair" status --porcelain) ]]
done

if $checks_only; then
  printf 'NATIVE QUALITY CHECKS PASSED (benchmark acceptance not run)\nEvidence: %s\n' "$run_dir" |
    tee -a "$live_log"
else
  printf 'QUALIFICATION PASSED\nQualification evidence: %s\n' "$run_dir" |
    tee -a "$live_log"
fi
