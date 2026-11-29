#!/usr/bin/env python3
"""Reject unlike work and report paired wall/charged-memory deltas."""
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
    groups = set()
    for line in (directory / "status.tsv").read_text().splitlines()[1:]:
        label, status, _ = line.split("\t")
        workload, rest = label.split("-", 1)
        scenario, pair, arm, mode = rest.rsplit("-", 3)
        key = (workload, scenario, mode, int(pair), arm)
        if mode != "trace":
            groups.add((workload, scenario, mode))
        files = [directory / (label + ext) for ext in (".json", ".ndjson")]
        path = next((p for p in files if p.exists()), None)
        if status != "0" or path is None:
            invalid.append(f"{label}: exit={status}; missing or failed proof; see sample log")
            continue
        row = load(path)
        if not row.get("work_equivalent"):
            invalid.append(f"{label}: unequal work")
            continue
        if mode == "trace":
            events = directory / (label + ".json.events.ndjson")
            if not events.exists() or not profile(events, row):
                invalid.append(f"{label}: missing trace or unsettled inspectors")
            continue
        memory_path = directory / (label + ".cgroup.json")
        memory = load(memory_path) if memory_path.exists() else None
        if memory:
            scope = Path(memory.get("scope", "")).name
            receipts = row.get("receipts", [])
            members = bool(scope) and all(
                any(line.startswith("0::") and line.endswith("/" + scope)
                    for line in receipt.get("cgroups") or [])
                for receipt in receipts
            )
            if not memory.get("valid") or not members:
                invalid.append(f"{label}: invalid attributable memory or receipt membership")
                continue
        samples[key] = (row, memory)
    regressions = []
    for workload, scenario, mode in sorted(groups):
        arms = ("candidate",) if mode == "elastic" else ("retained", "fresh", "released")
        for arm in arms:
            left, right, peaks_a, peaks_b, deltas = [], [], [], [], []
            for pair in range(1, repeats + 1):
                a = samples.get((workload, scenario, mode, pair, "candidate"))
                b = samples.get((workload, scenario, "default", pair, arm))
                if not a or not b or identity(a[0]) != identity(b[0]):
                    invalid.append(f"{workload}/{scenario}/{mode} pair {pair} vs {arm}: missing or unequal identity/work")
                    continue
                x, y = a[0]["elapsed_ms"], b[0]["elapsed_ms"]
                left.append(x); right.append(y); deltas.append(100 * (x / y - 1))
                if a[1] and b[1]:
                    peaks_a.append(a[1]["peak_bytes"]); peaks_b.append(b[1]["peak_bytes"])
            if len(left) != repeats:
                continue
            delta = 100 * (median(left) / median(right) - 1)
            print(f"{workload}/{scenario}/{mode} vs {arm}: n={repeats}, wall {median(left):.2f} vs {median(right):.2f} ms, range {min(left):.2f}..{max(left):.2f} vs {min(right):.2f}..{max(right):.2f}, delta {delta:+.2f}%; pairs {deltas}")
            if repeats >= 3 and delta > 10:
                regressions.append(f"wall {workload}/{scenario}/{mode}/{arm}: {delta:+.2f}%")
            if len(peaks_a) == repeats:
                peak_delta = 100 * (median(peaks_a) / median(peaks_b) - 1)
                print(f"  attributable peak bytes {median(peaks_a)} vs {median(peaks_b)} ({peak_delta:+.2f}%)")
                if repeats >= 3 and peak_delta > 20:
                    regressions.append(f"memory {workload}/{scenario}/{mode}/{arm}: {peak_delta:+.2f}%")
            else:
                print("  attributable peak unavailable; no memory signoff")
    for reason in invalid:
        print("REJECTED:", reason)
    for reason in regressions:
        print("INVESTIGATE:", reason)
    if not any(p.name.endswith(".cgroup.json") for p in directory.iterdir()):
        print("Attributable memory unqualified: see cgroup-self-test.json")
    if repeats < 3:
        print("SMOKE ONLY; not performance acceptance")
    return int(bool(invalid or regressions))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], int(sys.argv[2])))
