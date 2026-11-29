#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
baseline=42394bd21764d507253a57b7815bc6df2a547053
repeats=3
log_root="$root/.blitz/qualification"
fresh=false

usage() {
  cat <<'HELP'
Usage: bash scripts/qualify-release.sh [--fresh] [--repeats N] [--log-dir PATH]
Runs Linux release qualification in Docker from the current committed tree.
N defaults to 3 and must be at least 3. Matching runs resume passed gates.
HELP
}

while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --fresh) fresh=true; shift ;;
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
  for tool in docker flock sha256sum; do command -v "$tool" || return; done
  docker version --format '{{.Server.Version}}' || return
  [[ -z $(git status --porcelain --untracked-files=normal) ]] ||
    { echo 'Commit or move local changes before running qualification.'; return 1; }
  git cat-file -e "$baseline^{commit}" || return
}
preflight 2>&1 | tee "$log" >>"$live_log"

# Install the workflow's process and Git capabilities in disposable images.
image27="blitz-qualify:otp27"
image28="blitz-qualify:otp28"
build_image() {
  local tag=$1 base=$2
  docker build --provenance=false --tag "$tag" - <<DOCKERFILE
FROM ${base}
RUN apt-get update && apt-get install -y --no-install-recommends git procps ca-certificates && rm -rf /var/lib/apt/lists/*
DOCKERFILE
}

step=toolchain-images
log="$log_root/toolchain-images.log"
build_image "$image27" elixir:1.18.4-otp-27-slim 2>&1 | tee "$log" >>"$live_log"
build_image "$image28" elixir:1.19.5-otp-28-slim 2>&1 | tee -a "$log" >>"$live_log"
id27=$(docker image inspect --format '{{.Id}}' "$image27")
id28=$(docker image inspect --format '{{.Id}}' "$image28")
revision=$(git rev-parse HEAD)

fingerprint=$(
  {
    printf '%s\n' "$revision" "$baseline" "$id27" "$id28" "$repeats"
    uname -a
    cat /proc/sys/kernel/random/boot_id
    docker info --format '{{.ID}} {{.CgroupVersion}} {{.NCPU}} {{.MemTotal}}'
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
  } 2>&1 | tee "$log" >>"$live_log"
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

container() {
  local pair=$1 work=$2 image
  shift 2
  if [[ $pair == 27 ]]; then image=$id27; else image=$id28; fi
  docker run --rm --init --user "$(id -u):$(id -g)" \
    --volume "$run_dir:/qualification" --workdir "/qualification/$work" \
    --env "HOME=/qualification/home$pair" "$image" "$@"
}

step=verify-checkouts
log="$run_dir/logs/$step.log"
{ checkout otp27 "$revision" && checkout otp28 "$revision" && checkout baseline "$baseline"; } 2>&1 | tee "$log" >>"$live_log"

provision() {
  local pair=$1
  gate "provision-otp$pair" container "$pair" "otp$pair" bash -ec '
    elixir --version
    timeout --version | grep -q "GNU coreutils"
    command -v kill
    mix local.hex --force
    mix local.rebar --force
  '
}

# Stop on a known performance failure before spending time on release suites.
provision 28
gate baseline-build container 28 baseline bash -ec 'mix deps.get && mix compile'
gate candidate-build container 28 otp28 bash -ec 'mix deps.get && mix compile --warnings-as-errors'

benchmark_pair() {
  local scenario=$1
  rm -f -- "$run_dir/results/$scenario.ndjson"
  container 28 otp28 bash -ec '
    scenario=$1 repeats=$2
    for mode in baseline nominal; do
      mix run bench/run.exs -- --mode "$mode" --scenario "$scenario" \
        --baseline /qualification/baseline --repeats "$repeats" \
        --estimates controlled --fixture-dir "/qualification/fixtures/$scenario" \
        --output "/qualification/results/$scenario.ndjson"
    done
    mix run bench/compare.exs -- --point-gate "/qualification/results/$scenario.ndjson"
  ' bash "$scenario" "$repeats"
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
container 28 otp28 bash -ec '
  mix run bench/compare.exs -- --release-gate /qualification/results/*.ndjson
' 2>&1 | tee "$log" >>"$live_log"
printf 'PASS benchmark acceptance\n' | tee -a "$live_log"

# One complete suite per supported toolchain. Additional stress, seed and
# resource-profile experiments belong to focused diagnostics, not routine QC.
for pair in 28 27; do
  if [[ $pair == 27 ]]; then provision 27; fi
  gate "release-otp$pair" container "$pair" "otp$pair" \
    bash scripts/ci.sh --release-check --log-dir "/qualification/logs/ci-otp$pair"
done
printf 'QUALIFICATION PASSED\nQualification evidence: %s\n' "$run_dir" | tee -a "$live_log"
