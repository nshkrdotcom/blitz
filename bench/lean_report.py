#!/usr/bin/env python3
"""Reject unlike work and report paired wall-time deltas and sampled PSS."""
import json
from pathlib import Path
import statistics
import sys


def median(values):
    return statistics.median(values)


def load(path):
    if path.suffix == ".ndjson":
        rows = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
        if len(rows) != 1:
            raise ValueError(f"expected one sample: {path}")
        return rows[0]
    return json.loads(path.read_text())


def identity(row):
    if row.get("schema") == "blitz-representative-v1":
        proof = row["proof"]
        # Compare real child context as well as independent expected work.
        return [row["inputs"], row["graph"], proof["expected"],
                sorted((r["project"], r["argv"], r["cwd"], json.dumps(r["env"], sort_keys=True), r["mix"],
                        r["elixir"], r["otp"], r["schedulers"], r["online"])
                       for r in row["receipts"])]
    proof = row.get("work_proof") or {}
    return [row.get("fixture"), row.get("expected_work"), proof.get("commands"),
            proof.get("receipts"), proof.get("actual_skip_set")]


def profile(path, row):
    events = [json.loads(line) for line in path.read_text().splitlines()]
    live = peak = admitted = completed = 0
    for event in events:
        if event["fields"].get("id") != "mix-inspection":
            continue
        if event["event"] == "admitted":
            admitted += 1
            live += 1
            peak = max(peak, live)
        elif event["event"] == "completed":
            completed += 1
            live -= 1
    metrics = next((event["fields"] for event in reversed(events)
                    if event["event"] == "impact_metrics"), {})
    print(f"Trace {path.name}: inspector starts={admitted}, completions={completed}, peak={peak}")
    for key in ("inspector_cache_hits", "project_observations", "file_opens", "file_bytes"):
        if key in metrics:
            print(f"  {key}: {metrics[key]}")
    for task in sorted({record["task"] for record in row["actual_results"]}):
        records = [record for record in row["actual_results"] if record["task"] == task]
        durations = sum(record.get("duration_ms") or 0 for record in records)
        waits = sum(record.get("queue_wait_ms") or 0 for record in records)
        print(f"  {task}: {len(records)} executed, cumulative command {durations} ms, queue {waits} ms")
    return admitted == completed


def main(directory, repeats):
    directory = Path(directory)
    samples = {}
    invalid = []
    diagnostics = []
    groups = set()
    pss_runs = {}
    for line in (directory / "status.tsv").read_text().splitlines()[1:]:
        label, status, _ = line.split("\t")
        workload, rest = label.split("-", 1)
        scenario, pair, arm, mode = rest.rsplit("-", 3)
        key = (workload, scenario, mode, int(pair), arm)
        if mode not in ("trace", "pss"):
            groups.add((workload, scenario, mode))
        files = [directory / (label + ext) for ext in (".json", ".ndjson")]
        path = next((p for p in files if p.exists()), None)
        if status != "0" or path is None:
            issues = diagnostics if mode == "pss" else invalid
            issues.append(f"{label}: exit={status}; missing or failed proof; see sample log")
            continue
        row = load(path)
        if not row.get("work_equivalent"):
            issues = diagnostics if mode == "pss" else invalid
            issues.append(f"{label}: unequal work")
            continue
        if mode == "trace":
            events = directory / (label + ".json.events.ndjson")
            if not events.exists() or not profile(events, row):
                invalid.append(f"{label}: missing trace or unsettled inspectors")
            continue
        if mode == "pss":
            pss_path = directory / (label + ".pss.json")
            reading = load(pss_path) if pss_path.exists() else {}
            peak = reading.get("peak")
            if not peak or reading.get("returncode") != 0:
                diagnostics.append(f"{label}: no usable PSS samples")
                continue
            pss_runs[arm] = (row, peak, reading)
            continue
        samples[key] = row
    regressions = []
    for workload, scenario, mode in sorted(groups):
        arms = ("candidate",) if mode == "elastic" else ("retained", "fresh", "released")
        for arm in arms:
            left, right, deltas = [], [], []
            for pair in range(1, repeats + 1):
                a = samples.get((workload, scenario, mode, pair, "candidate"))
                b = samples.get((workload, scenario, "default", pair, arm))
                if not a or not b or identity(a) != identity(b):
                    invalid.append(f"{workload}/{scenario}/{mode} pair {pair} vs {arm}: missing or unequal identity/work")
                    continue
                x, y = a["elapsed_ms"], b["elapsed_ms"]
                left.append(x); right.append(y); deltas.append(100 * (x / y - 1))
            if len(left) != repeats:
                continue
            delta = 100 * (median(left) / median(right) - 1)
            print(f"{workload}/{scenario}/{mode} vs {arm}: n={repeats}, wall {median(left):.2f} vs {median(right):.2f} ms, range {min(left):.2f}..{max(left):.2f} vs {min(right):.2f}..{max(right):.2f}, delta {delta:+.2f}%; pairs {deltas}")
            if repeats >= 3 and delta > 10:
                regressions.append(f"wall {workload}/{scenario}/{mode}/{arm}: {delta:+.2f}%")
    if pss_runs:
        print("Cold development sample: process-tree PSS in MiB")
        candidate = pss_runs.get("candidate")
        for arm, (row, peak, reading) in pss_runs.items():
            equivalent = bool(candidate and identity(candidate[0]) == identity(row))
            relation = "" if equivalent else "; work differs or candidate unavailable"
            baseline = reading["baseline"]["pss_bytes"] / 1024**2
            print(
                f"  {arm}: {peak['pss_bytes'] / 1024**2:.1f} MiB sampled max, "
                f"{baseline:.1f} MiB at start, "
                f"{peak['processes']} processes at max, {reading['samples']} sweeps, "
                f"{reading['missing_process_reads']} missed reads{relation}"
            )
    for issue in diagnostics:
        print("PSS UNAVAILABLE:", issue)
    for reason in invalid:
        print("REJECTED:", reason)
    for reason in regressions:
        print("INVESTIGATE:", reason)
    if repeats < 3:
        print("SMOKE ONLY; not performance acceptance")
    return int(bool(invalid or regressions))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], int(sys.argv[2])))
