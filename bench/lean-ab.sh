#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"

smoke=false
local_smoke=false
count=20
host_cpus=$(nproc 2>/dev/null || echo 4)
default_max_cpu=$((host_cpus / 3))
((default_max_cpu < 2)) && default_max_cpu=2
((default_max_cpu > 8)) && default_max_cpu=8
max_cpu="$default_max_cpu"
while (($#)); do
  case "$1" in
    --smoke) smoke=true; shift ;;
    --local-smoke) local_smoke=true; shift ;;
    --representative) shift ;;
    --count) count=${2:?missing project count}; shift 2 ;;
    --max-cpu) max_cpu=${2:?missing max-cpu}; shift 2 ;;
    *) echo 'Usage: bash bench/lean-ab.sh [--smoke|--local-smoke] [--representative] [--count 10..30] [--max-cpu N|all]' >&2; exit 2 ;;
  esac
done
[[ $count =~ ^([12][0-9]|30)$ ]]
[[ $max_cpu == all || $max_cpu =~ ^[1-9][0-9]*$ ]]

active_pgid=""
interrupted=0
terminate_active() {
  local pgid=$active_pgid
  active_pgid=""
  if [[ -n $pgid ]]; then
    kill -TERM -- "-$pgid" 2>/dev/null || kill -TERM "$pgid" 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      kill -0 -- "-$pgid" 2>/dev/null || kill -0 "$pgid" 2>/dev/null || return 0
      sleep 0.2
    done
    kill -KILL -- "-$pgid" 2>/dev/null || kill -KILL "$pgid" 2>/dev/null || true
  fi
}
on_signal() {
  local sig=$1 code=$2
  interrupted=1
  trap - INT TERM
  printf '\nReceived %s; stopping active benchmark process group...\n' "$sig" >&2
  terminate_active
  exit "$code"
}
trap 'on_signal SIGINT 130' INT
trap 'on_signal SIGTERM 143' TERM

mkdir -p "$root/.blitz/bench"
run=$(mktemp -d "${root}/.blitz/bench/lean.XXXXXXXX")
log="$run/logs"
mkdir "$log"
progress_log="$log/progress.log"
details_log="$log/details.log"
touch "$progress_log" "$details_log"
printf 'Results: %s\n' "$log"
printf 'Watch this run from another terminal: tail -f %q\n' "$details_log"
printf 'CPU budget per sample: %s (host CPUs: %s; override with --max-cpu N|all)\n' "$max_cpu" "$host_cpus"

progress() { printf '%s\n' "$*" | tee -a "$progress_log" "$details_log"; }

capture() {
  local output=$1
  shift
  setsid bash -c 'set -o pipefail; output=$1; details=$2; shift 2; "$@" 2>&1 | tee "$output" | tee -a "$details"' _ "$output" "$details_log" "$@" &
  active_pgid=$!
  local rc=0
  wait "$active_pgid" || rc=$?
  active_pgid=""
  if ((interrupted)); then exit 130; fi
  return "$rc"
}

build() (
  cd "$1"
  mix deps.get && sha256sum -c <<< "$2" && mix compile --warnings-as-errors
)
export -f build
if $local_smoke; then
  for scenario in workspace-warm workspace-dirty workspace-missing-deps; do
    progress "Running $scenario"
    capture "$log/$scenario.log" mix run bench/run.exs -- --mode nominal --scenario "$scenario" --repeats 1 \
      --output "$log/$scenario.ndjson" | tee -a "$progress_log"
  done
  exit 0
fi
names=(candidate retained fresh released)
revisions=("$(git rev-parse HEAD)" ae6b2f3a3286c01d674d5fa1fc46ae4db6379673 d1ec3a6d0ca634c81980fbdba973d0d4ac107eae 42394bd21764d507253a57b7815bc6df2a547053)
paths=("$root")
setup_status=(0)
# The generated workload must sit outside any source repository's Git inventory.
workload=$(mktemp -d "${TMPDIR:-/tmp}/blitz-workload.XXXXXXXX")
fixture="$workload/fixture"
printf '%s\n' "$workload" > "$log/workload-path.txt"

# Record uncommitted candidate content with an isolated index and object store.
snapshot() (
  export GIT_ALTERNATE_OBJECT_DIRECTORIES="$(git rev-parse --absolute-git-dir)/objects"
  export GIT_INDEX_FILE="$run/index" GIT_OBJECT_DIRECTORY="$run/objects"
  mkdir -p "$GIT_OBJECT_DIRECTORY"
  git read-tree HEAD
  git add -A
  git diff --cached --check
  git write-tree
)
snapshot > "$log/candidate.tree"
{
  elixir --version
  mix --version
  uname -srm
  grep Cpus_allowed_list /proc/self/status
  printf 'MAX_CPU=%q\n' "$max_cpu"
  printf 'ELIXIR_ERL_OPTIONS=%q\n' "${ELIXIR_ERL_OPTIONS-<unset>}"
  printf 'ERL_FLAGS=%q\n' "${ERL_FLAGS-<unset>}"
  printf 'ERL_AFLAGS=%q\n' "${ERL_AFLAGS-<unset>}"
  printf 'ERL_ZFLAGS=%q\n' "${ERL_ZFLAGS-<unset>}"
  sha256sum bench/{representative,measurement}.exs bench/{pss_measure,lean_report}.py mix.lock
} > "$log/host.txt"

printf 'arm\trevision\ttree\n' > "$log/revisions.tsv"
for i in 0 1 2 3; do
  revision=${revisions[i]}
  tree=$(git rev-parse "$revision^{tree}")
  if ((i == 0)); then
    tree=$(cat "$log/candidate.tree")
  else
    progress "Building ${names[i]} ($revision)"
    path="$run/${names[i]}"
    mkdir "$path"
    git archive "$revision" | tar -x -C "$path"
    paths+=("$path")
    status=0
    locked=$(sha256sum "$path/mix.lock")
    capture "$log/${names[i]}-setup.log" build "$path" "$locked" > /dev/null || status=$?
    setup_status+=("$status")
    if ((status)); then progress "Setup failed for ${names[i]}. See $log/${names[i]}-setup.log"; else progress "Built ${names[i]}"; fi
  fi
  printf '%s\t%s\t%s\n' "${names[i]}" "$revision" "$tree" >> "$log/revisions.tsv"
done
progress "Checking candidate dependencies and build"
locked=$(sha256sum mix.lock)
capture "$log/candidate-setup.log" build "$root" "$locked" > /dev/null
progress "Preparing $count fixture projects and Dialyzer PLTs"
touch "$log/fixture-setup.log"
progress "Full fixture setup log: tail -f $(printf '%q' "$log/fixture-setup.log")"
capture "$log/fixture-setup.log" mix run --no-compile bench/representative.exs -- setup "$fixture" /dev/null "$count" cold default heavy | \
  awk '/^Fixture project |^Provisioned |^\*\*/ {print; fflush()}' | tee -a "$progress_log"
mv "$fixture" "$workload/provisioned"

repeats=3
total=128
if $smoke; then
  repeats=1
  total=22
fi
sample_number=0
progress "Running $total samples, including separate memory and trace runs"
printf 'sample\tstatus\telapsed_seconds_including_setup\n' > "$log/status.tsv"
run_arm() {
  local pipeline=$1 scenario=$2 pair=$3 i=$4 mode=$5
  local label="$pipeline-$scenario-$pair-${names[i]}-$mode" status="${setup_status[i]}" start=$SECONDS
  local -a cmd=(mix run --no-compile "$root/bench/representative.exs" -- sample "$fixture" "$log/$label.json" "$count" "$scenario" "$mode" "$pipeline" "$max_cpu")
  sample_number=$((sample_number + 1))
  progress "[$sample_number/$total] Starting $label"
  if ((status == 0)); then
    if [[ -d $fixture ]]; then
      # Preserve prior diagnostic inputs only until the next sample takes its place.
      python3 -c 'from pathlib import Path; import shutil,sys; p=Path(sys.argv[1]); assert (p/".blitz-benchmark-owned").is_file(); shutil.rmtree(p)' "$fixture"
    fi
    cp -a "$workload/provisioned" "$fixture"
    if [[ $mode == pss ]]; then
      cmd=(python3 "$root/bench/pss_measure.py" --output "$log/$label.pss.json" -- "${cmd[@]}")
    fi
    setsid bash -c 'set -o pipefail; cd "$1" && shift; log_file=$1; details=$2; shift 2; "$@" 2>&1 | tee "$log_file" >> "$details"' _ "${paths[i]}" "$log/$label.log" "$details_log" "${cmd[@]}" &
    active_pgid=$!
    wait "$active_pgid" || status=$?
    active_pgid=""
    if ((interrupted)); then exit 130; fi
  fi
  printf '%s\t%s\t%s\n' "$label" "$status" "$((SECONDS-start))" >> "$log/status.tsv"
  if ((status == 0)); then
    progress "$label finished in $((SECONDS-start))s including setup and proof"
  else
    progress "$label failed (exit $status). See $log/$label.log"
  fi
}

for pipeline in dev heavy; do
  if [[ $pipeline == dev ]]; then scenarios=(force cold warm leaf transitive config missing-checkout); else scenarios=(cold warm transitive); fi
  if $smoke; then scenarios=(cold warm); fi
  for scenario in "${scenarios[@]}"; do
    for ((pair=1; pair<=repeats; pair++)); do
      if ((pair % 2)); then order=(0 1 2 3); else order=(3 2 1 0); fi
      for i in "${order[@]}"; do run_arm "$pipeline" "$scenario" "$pair" "$i" default; done
      if [[ $pipeline == dev && $scenario == cold ]]; then run_arm "$pipeline" "$scenario" "$pair" 0 elastic; fi
    done
  done
done
progress "Sampling process-tree PSS on separate Cold development runs"
for i in 0 1 2 3; do run_arm dev cold 1 "$i" pss; done
run_arm dev config 1 0 trace
snapshot > "$log/candidate-after.tree"
cmp "$log/candidate.tree" "$log/candidate-after.tree"
capture "$log/comparison.txt" python3 bench/lean_report.py "$log" "$repeats" | tee -a "$progress_log"
