#!/usr/bin/env bash
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"

smoke=false
local_smoke=false
count=
cold_only=false
released=false
diagnostics=false
reuse_inspector=false
pairs=1
retained_ref=ae6b2f3a3286c01d674d5fa1fc46ae4db6379673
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
    --cold-only) cold_only=true; shift ;;
    --pairs) pairs=${2:?missing pair count}; shift 2 ;;
    --released) released=true; shift ;;
    --diagnostics) diagnostics=true; shift ;;
    --reuse-inspector) reuse_inspector=true; shift ;;
    --retained-ref) retained_ref=${2:?missing comparator ref}; shift 2 ;;
    --count) count=${2:?missing project count}; shift 2 ;;
    --max-cpu) max_cpu=${2:?missing max-cpu}; shift 2 ;;
    *) echo 'Usage: bash bench/lean-ab.sh [--smoke|--local-smoke] [--representative] [--count 10..30] [--max-cpu N|all] [--cold-only [--pairs 1|3] [--released] [--diagnostics] [--reuse-inspector] [--retained-ref REF]]' >&2; exit 2 ;;
  esac
done
if $cold_only; then
  if $smoke || $local_smoke || [[ $max_cpu == all || ! $pairs =~ ^(1|3)$ ]]; then
    echo '--cold-only requires --pairs 1 or 3, a numeric CPU ceiling, and no smoke flags' >&2
    exit 2
  fi
  count=${count:-10}
else
  if $released || $diagnostics || $reuse_inspector || [[ $pairs != 1 || $retained_ref != ae6b2f3a3286c01d674d5fa1fc46ae4db6379673 ]]; then
    echo 'Focused options require --cold-only' >&2; exit 2
  fi
  count=${count:-20}
fi
[[ $count =~ ^([12][0-9]|30)$ ]]
[[ $max_cpu == all || $max_cpu =~ ^[1-9][0-9]*$ ]]

names=(candidate retained fresh released)
revisions=(HEAD "$retained_ref" d1ec3a6d0ca634c81980fbdba973d0d4ac107eae 42394bd21764d507253a57b7815bc6df2a547053)
if $cold_only; then
  names=(candidate retained)
  revisions=(HEAD "$retained_ref")
  if $released; then
    names+=(released)
    revisions+=(42394bd21764d507253a57b7815bc6df2a547053)
  fi
fi
if ! $local_smoke; then
  missing=0
  for i in "${!names[@]}"; do
    if ! revision=$(git rev-parse --verify "${revisions[i]}^{commit}" 2>/dev/null); then
      printf 'Missing required Git ref for %s: %s\n' "${names[i]}" "${revisions[i]}" >&2
      missing=1
    else
      revisions[i]=$revision
    fi
  done
  if ((missing)); then
    echo 'Import into a checkout containing the historical commits; no setup attempted.' >&2
    exit 2
  fi
  if $cold_only && $released && { ! command -v patch >/dev/null || [[ ! -f bench/released-cpu.patch ]]; }; then
    echo 'Released comparator unavailable: GNU patch or bench/released-cpu.patch missing.' >&2
    exit 2
  fi
fi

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

printf 'arm\trevision\ttree\tinstrumentation\n' > "$log/revisions.tsv"
for i in "${!names[@]}"; do
  instrumentation=none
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
    if $cold_only && [[ ${names[i]} == released ]]; then
      patch_file="$root/bench/released-cpu.patch"
      instrumentation="instrumented:$(sha256sum "$patch_file" | cut -d' ' -f1)"
      cp "$patch_file" "$log/released-cpu.patch"
      if ! (cd "$path" && patch --batch --forward --fuzz=0 -p1 --dry-run < "$patch_file" &&
          patch --batch --forward --fuzz=0 -p1 < "$patch_file") > "$log/released-patch.log" 2>&1; then
        progress "Released comparator unavailable: patch failed; see $log/released-patch.log"
        exit 2
      fi
    fi
    locked=$(sha256sum "$path/mix.lock")
    capture "$log/${names[i]}-setup.log" build "$path" "$locked" > /dev/null || status=$?
    setup_status+=("$status")
    if ((status)); then
      progress "Setup failed for ${names[i]}. See $log/${names[i]}-setup.log"
      if $cold_only; then
        printf '%s\t%s\t%s\t%s\n' "${names[i]}" "$revision" "$tree" "$instrumentation" >> "$log/revisions.tsv"
        progress "Required comparator ${names[i]} unavailable; no focused timing attempted"
        exit 1
      fi
    else
      progress "Built ${names[i]}"
    fi
  fi
  printf '%s\t%s\t%s\t%s\n' "${names[i]}" "$revision" "$tree" "$instrumentation" >> "$log/revisions.tsv"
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
if $cold_only; then
  # Hash the single provisioned tree (including build/deps/PLTs) outside timing.
  fixture_id=$(tar -C "$workload/provisioned" --sort=name -cf - . | sha256sum | cut -d' ' -f1)
  printf '%s\n' "$fixture_id" > "$workload/provisioned/.blitz-benchmark-fixture-id"
  printf '%s\n' "$fixture_id" > "$log/fixture-id.txt"
  printf 'sample\tarm\tpair\tpipeline\tscenario\tmode\tcount\tmax_cpu\n' > "$log/plan.tsv"
  for ((pair=1; pair<=pairs; pair++)); do
    for ((offset=0; offset<${#names[@]}; offset++)); do
      i=$offset
      if ((pair % 2 == 0)); then i=$((${#names[@]} - 1 - offset)); fi
      arm=${names[i]}
      printf 'dev-cold-%s-%s-default\t%s\t%s\tdev\tcold\tdefault\t%s\t%s\n' \
        "$pair" "$arm" "$arm" "$pair" "$count" "$max_cpu" >> "$log/plan.tsv"
    done
  done
  if $diagnostics; then
    for arm in candidate retained; do
      printf 'dev-cold-1-%s-trace\t%s\t1\tdev\tcold\ttrace\t%s\t%s\n' \
        "$arm" "$arm" "$count" "$max_cpu" >> "$log/plan.tsv"
    done
  fi
fi

repeats=3
total=128
if $smoke; then
  repeats=1
  total=22
fi
if $cold_only; then
  repeats=$pairs
  total=$((pairs * ${#names[@]}))
  if $diagnostics; then total=$((total + 2)); fi
fi
sample_number=0
progress "Running $total planned samples"
printf 'sample\tstatus\telapsed_seconds_including_setup\n' > "$log/status.tsv"
run_arm() {
  local pipeline=$1 scenario=$2 pair=$3 i=$4 mode=$5
  local label="$pipeline-$scenario-$pair-${names[i]}-$mode" status="${setup_status[i]}" start=$SECONDS
  local -a cmd=(mix run --no-compile "$root/bench/representative.exs" -- sample "$fixture" "$log/$label.json" "$count" "$scenario" "$mode" "$pipeline" "$max_cpu")
  if $cold_only; then
    cmd+=("${names[i]}" "$pair" "$fixture_id")
    if $reuse_inspector && (( i == 0 )); then cmd+=(--reuse-inspector); fi
  fi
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

if $cold_only; then
  for ((pair=1; pair<=pairs; pair++)); do
    for ((offset=0; offset<${#names[@]}; offset++)); do
      i=$offset
      if ((pair % 2 == 0)); then i=$((${#names[@]} - 1 - offset)); fi
      run_arm dev cold "$pair" "$i" default
    done
  done
  if $diagnostics; then
    progress 'Running separate cold diagnostics (not timing samples)'
    for i in 0 1; do run_arm dev cold 1 "$i" trace; done
  fi
else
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
fi
snapshot > "$log/candidate-after.tree"
cmp "$log/candidate.tree" "$log/candidate-after.tree"
report_args=("$log" "$repeats")
if $cold_only; then
  report_args+=(--focused "${names[@]}")
  if $diagnostics; then report_args+=(--diagnostics); fi
  if $reuse_inspector; then report_args+=(--reuse-inspector); fi
fi
capture "$log/comparison.txt" python3 bench/lean_report.py "${report_args[@]}" | tee -a "$progress_log"
