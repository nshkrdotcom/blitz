#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"
baseline=42394bd21764d507253a57b7815bc6df2a547053
repeats=5
log_root="$root/.blitz/qualification"
fresh=false

usage() {
  cat <<'HELP'
Usage: bash scripts/qualify-release.sh [--fresh] [--repeats N] [--log-dir PATH]
Runs Linux release qualification in Docker from the current committed tree.
N defaults to 5 and must be at least 3. Matching runs resume passed gates.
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
  local -a limits=()
  case "${qualification_profile:-host}" in
    tight-memory) limits=(--memory 2500m --memory-swap 2500m --cpus 8) ;;
    elastic-cpu) limits=(--memory 4g --cpus 2) ;;
    fractional-*) limits=(--memory 4g --cpus "${qualification_profile#fractional-}") ;;
  esac
  docker run --rm --init "${limits[@]}" --user "$(id -u):$(id -g)" \
    --volume "$run_dir:/qualification" --workdir "/qualification/$work" \
    --env "HOME=/qualification/home$pair" "$image" "$@"
}

step=verify-checkouts
log="$run_dir/logs/$step.log"
{ checkout otp27 "$revision" && checkout otp28 "$revision" && checkout baseline "$baseline"; } 2>&1 | tee "$log" >>"$live_log"

for pair in 27 28; do
  gate "provision-otp$pair" container "$pair" "otp$pair" bash -ec '
    elixir --version
    timeout --version
    timeout --version | grep -q "GNU coreutils"
    command -v kill
    mix local.hex --force
    mix local.rebar --force
  '
  gate "release-otp$pair" container "$pair" "otp$pair" \
    bash scripts/ci.sh --release-check --log-dir "/qualification/logs/ci-otp$pair"
done

gate targeted-otp28 container 28 otp28 bash -ec '
  mix test --only scheduler_regression --warnings-as-errors
  mix test test/blitz/{identity,dependency_state,acquisition_integration,store_v2,test_state,admission,elastic_cpu,runner_policy,runner_adapter,process_execution,output_buffer,resource_runner,resources,cli,mix_workspace}_test.exs --warnings-as-errors
'
for seed in 0 20261128; do
  gate "seed-$seed" container 28 otp28 mix test --warnings-as-errors --seed "$seed"
done
gate baseline-build container 28 baseline bash -ec 'mix deps.get && mix compile'

benchmark() {
  local file=$1
  shift
  rm -f -- "$run_dir/results/$file.ndjson"
  container 28 otp28 mix run bench/run.exs -- --repeats "$repeats" \
    --output "/qualification/results/$file.ndjson" "$@"
}

cell() {
  local name=$1
  shift
  # Checkpoint both the command log and its corresponding NDJSON.
  if [[ ! -s $run_dir/results/$name.ndjson ]] ||
    ! sha256sum --check --status "$run_dir/results/$name.sha256" 2>/dev/null; then
    rm -f -- "$run_dir/logs/$name.log.passed"
  fi
  gate "$name" benchmark "$name" "$@"
  sha256sum "$run_dir/results/$name.ndjson" >"$run_dir/results/$name.sha256"
}

gate capacity container 28 otp28 mix run --no-start -e \
  'IO.puts(max(1, div(Blitz.Resources.detect().cpu_millicpus, 1000)))'
capacity=$(tail -n 1 "$run_dir/logs/capacity.log")
[[ $capacity =~ ^[1-9][0-9]*$ ]]

for scenario in cpu io heterogeneous memory workspace-cold workspace-warm workspace-dirty workspace-force; do
  for mode in baseline nominal elastic strict-memory; do
    cell "$scenario-$mode" --scenario "$scenario" --mode "$mode" --telemetry \
      --baseline /qualification/baseline
  done
  cpu=1
  while ((cpu <= capacity)); do
    cell "$scenario-fixed-$cpu" --scenario "$scenario" --mode fixed --cpu "$cpu"
    cpu=$((cpu * 2))
  done
  if ((capacity & (capacity - 1))); then
    cell "$scenario-fixed-$capacity" --scenario "$scenario" --mode fixed --cpu "$capacity"
  fi
done

for scenario in workspace-docs workspace-missing-deps; do
  cell "$scenario-nominal" --scenario "$scenario"
done
for scenario in cpu workspace-cold workspace-force; do
  cell "$scenario-sequential" --scenario "$scenario" --mode sequential
  for mode in baseline nominal; do
    cell "$scenario-$mode-defaults" --scenario "$scenario" --mode "$mode" \
      --estimates defaults --telemetry --baseline /qualification/baseline
  done
done
for mode in nominal strict-memory; do
  qualification_profile=tight-memory cell "tight-memory-$mode" --mode "$mode" \
    --scenario memory --allocation-mib 96 --delay-ms 1000 --telemetry
done
for mode in nominal elastic; do
  qualification_profile=elastic-cpu cell "quota-io-$mode" --mode "$mode" \
    --scenario io --jobs 4 --delay-ms 4000 --telemetry
done
for quota in 0.25 1.5 1.9 3.9; do
  qualification_profile="fractional-$quota" cell "quota-cpu-$quota" --scenario cpu \
    --jobs 3 --iterations 100000 --telemetry
done
cell synthetic-policy --scenario matrix

# Keep this gate live so a prior report never substitutes for current evidence.
step=benchmark-acceptance
log="$run_dir/logs/$step.log"
container 28 otp28 bash -ec '
  mix run bench/compare.exs -- --release-gate /qualification/results/*.ndjson
' 2>&1 | tee "$log" >>"$live_log"
printf 'PASS benchmark acceptance\nQualification evidence: %s\n' "$run_dir" | tee -a "$live_log"
