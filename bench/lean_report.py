#!/usr/bin/env python3
"""Reject unlike work and report paired wall-time deltas and sampled PSS."""
import csv
import json
import math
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
        sample = row.get("sample", {})
        return [sample.get("fixture_id"), sample.get("pipeline"), row.get("scenario"),
                row.get("count"), row.get("projects"), row["inputs"], row["graph"],
                proof["expected"], proof["actual"], proof["selected"], proof["skipped"],
                sorted((r["project"], r["argv"], r["cwd"], json.dumps(r["env"], sort_keys=True), r["mix"],
                        r["elixir"], r["otp"], r["schedulers"], r["online"])
                       for r in row["receipts"])]
    proof = row.get("work_proof") or {}
    return [row.get("fixture"), row.get("expected_work"), proof.get("commands"),
            proof.get("receipts"), proof.get("actual_skip_set")]


def interval_stats(intervals):
    """Return union, cumulative time, peak overlap and first/last offsets in us."""
    edges = {}
    for start, end in intervals:
        if end < start:
            raise ValueError("negative interval")
        if end == start:
            continue
        edges[start] = edges.get(start, 0) + 1
        edges[end] = edges.get(end, 0) - 1
    live = peak = union = 0
    previous = None
    for at, change in sorted(edges.items()):
        if previous is not None and live:
            union += at - previous
        live += change
        peak = max(peak, live)
        previous = at
    return union, sum(end - start for start, end in intervals), peak


def show_intervals(name, intervals):
    if not intervals:
        print(f"  {name}: no observed intervals")
        return
    union, total, peak = interval_stats(intervals)
    first, last = min(a for a, _ in intervals), max(b for _, b in intervals)
    print(f"  {name}: n={len(intervals)}, covered={union / 1000:.2f} ms, "
          f"cumulative={total / 1000:.2f} ms, peak={peak}, "
          f"first..last={first / 1000:.2f}..{last / 1000:.2f} ms")


def profile(path, row):
    events = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
    if not events:
        return False
    submitted, live, waits, cleanup = {}, {}, {}, {}
    phases = {}
    invalid = []
    extended = any(e["event"] == "impact_job_submitted" for e in events)

    def interval(name, start, end):
        phases.setdefault(name, []).append((start, end))

    def opened(table, key, at, name):
        if key in table:
            invalid.append(f"duplicate {name}: {key}")
        table[key] = at

    for event in events:
        name, at, fields = event["event"], event["at"], event["fields"]
        item = fields.get("item")
        kind = fields.get("kind")
        if name == "impact_job_submitted":
            if item in submitted:
                invalid.append(f"duplicate submission: {item}")
            submitted[item] = (at, fields["phase"])
        elif name == "admitted":
            if extended:
                if item not in submitted:
                    invalid.append(f"unmatched admission: {item}")
                    continue
                start, phase = submitted.pop(item)
                interval(f"{phase} queue", start, at)
            elif kind == "command":
                phase = "command"
            else:
                continue  # retained has no matching internal completion event
            opened(live, item, (at, phase), "admission")
        elif (extended and name == "worker_released") or (not extended and name == "completed"):
            if item not in live:
                if extended or "duration_ms" in fields:
                    invalid.append(f"unmatched completion: {item}")
                continue
            start, phase = live.pop(item)
            interval(f"{phase} reservation", start, at)
            if item in cleanup:
                interval("cleanup wait", cleanup.pop(item), at)
        elif name == "worker_cleanup_wait":
            opened(cleanup, item, at, name)
        elif name in ("inspection_wait", "inspection_resumed"):
            key = (fields["occurrence"], fields["phase"])
            if name == "inspection_wait":
                opened(waits, key, at, name)
            elif key in waits:
                interval("inspection handoff wait", waits.pop(key), at)
            else:
                invalid.append(f"unmatched inspection resume: {key}")
        elif "duration_us" in fields:
            if name == "snapshot":
                name += " fresh" if fields.get("fresh?") else " ready"
            interval(name, at - fields["duration_us"], at)

    metrics = next((e["fields"] for e in reversed(events) if e["event"] == "impact_metrics"), {})
    scheduler = next((e["fields"] for e in reversed(events) if e["event"] == "run_finished"), {})
    print(f"Trace {path.name}: invocation {row['elapsed_ms']:.2f} ms; "
          "observed intervals (not kernel timestamps or a dependency DAG)")
    for phase in sorted(phases):
        show_intervals(phase, phases[phase])
    command = phases.get("command reservation", [])
    if command:
        covered, _, _ = interval_stats(command)
        print(f"  invocation without an observed command reservation: "
              f"{max(0, row['elapsed_ms'] - covered / 1000):.2f} ms")
    for key in ("planning_ms", "inspector_subprocesses", "inspector_cache_hits",
                "inspector_requests", "inspector_faults", "inspector_process_ms", "inspector_request_ms",
                "project_observations", "file_opens", "file_bytes", "tree_visits"):
        print(f"  {key}: {metrics.get(key, 'unavailable')}")
    for key in ("memory_probes", "memory_probe_ms", "preparation_ms", "verification_ms",
                "memory_wait_ms", "output_io_us"):
        print(f"  scheduler {key}: {scheduler.get(key, 'unavailable')}")
    if not extended:
        print("  preparation/verification intervals, inspector handoffs/cleanup, snapshot and "
              "publication intervals, synchronous memory intervals: unavailable")
        if row.get("sample", {}).get("arm") == "candidate":
            invalid.append("candidate extended profiling events missing")
    else:
        for phase in ("resolve queue", "resolve reservation", "prepare queue", "prepare reservation",
                      "verify queue", "verify reservation", "inspection queue", "inspection reservation",
                      "inspection handoff wait", "cleanup wait", "snapshot ready", "snapshot fresh",
                      "pending_publication", "inspection_publication", "result_publication",
                      "synchronous_memory_sample"):
            if phase not in phases:
                show_intervals(phase, [])
    for task in sorted({record["task"] for record in row["actual_results"]}):
        records = [record for record in row["actual_results"] if record["task"] == task]
        durations = [record.get("duration_ms") for record in records]
        queues = [record.get("queue_wait_ms") for record in records]
        runtime = sum(durations) if all(d is not None for d in durations) else "unavailable"
        queue = sum(queues) if all(q is not None for q in queues) else "unavailable"
        print(f"  {task}: {len(records)} executed, cumulative command {runtime} ms, queue {queue} ms")
    if live or submitted or waits or cleanup:
        invalid.append("unsettled intervals")
    if not command or not metrics or not scheduler:
        invalid.append("missing command or summary events")
    if len(command) != len(row["proof"]["expected"]):
        invalid.append("command intervals do not match expected work")
    for reason in invalid:
        print("  TRACE REJECTED:", reason)
    return not invalid


def read_tsv(path):
    with path.open(newline="") as file:
        return list(csv.DictReader(file, delimiter="\t"))


def focused_sample(directory, plan, fixture_id, status, reuse_inspector=False):
    label = plan["sample"]
    if status != "0":
        raise ValueError(f"exit={status}; see {label}.log")
    row = load(directory / f"{label}.json")
    expected_sample = {"arm": plan["arm"], "pair": int(plan["pair"]),
                       "pipeline": plan["pipeline"], "fixture_id": fixture_id,
                       "requested_cpu": int(plan["max_cpu"])}
    sample = dict(row.get("sample") or {})
    expected_reuse = reuse_inspector and plan["arm"] == "candidate"
    if (sample.pop("reuse_inspector", False) is not expected_reuse or
            row.get("schema") != "blitz-representative-v1" or sample != expected_sample or
            row.get("scenario") != plan["scenario"] or row.get("mode") != plan["mode"] or
            row.get("count") != int(plan["count"])):
        raise ValueError("sample/fixture/scenario identity differs from plan")
    proof = row["proof"]
    expected = sorted([project, task] for project in row["projects"]
                      for task in ("format", "compile", "test", "credo"))
    receipts = sorted([r["project"], r["argv"][0]] for r in row["receipts"])
    results = sorted([r["project_path"], r["task"]] for r in row["actual_results"])
    if (not row.get("work_equivalent") or row.get("error") is not None or
            len(set(row["projects"])) != row["count"] or len(row["projects"]) != row["count"] or
            proof["expected"] != expected or proof["actual"] != expected or receipts != expected or
            results != expected or proof["selected"] != len(expected) or proof["skipped"] != 0 or
            not all(proof.get(k) is True for k in ("receipts_ok", "results_ok", "stable_inputs",
                                                  "outputs", "materialized", "cpu_budget_ok")) or
            proof.get("evidence") is False or
            (plan["arm"] == "candidate" and proof.get("evidence") is not True) or
            any(r.get("exit_code") != 0 or r.get("status") != "passed" for r in row["actual_results"])):
        raise ValueError("failed or unequal work; inspect proof and actual receipts/results")
    budgets = row["cpu_budgets"]
    explicit = int(plan["max_cpu"]) * 1000
    if (len(budgets) != 1 or budgets[0].get("explicit_cpu_mcpu") != explicit or
            not isinstance(budgets[0].get("nominal_mcpu"), int) or
            not 0 < budgets[0]["nominal_mcpu"] <= explicit):
        raise ValueError("effective CPU budget unavailable or invalid")
    if plan["arm"] != "released" and row.get("cpu_detections") != budgets:
        raise ValueError("CPU discovery changed or differs from scheduler startup")
    if not math.isfinite(row["elapsed_ms"]) or row["elapsed_ms"] <= 0:
        raise ValueError("invalid elapsed time")
    return row


def focused_main(directory, repeats, arms, diagnostics, reuse_inspector=False):
    """Use the planned matrix, not the set of surviving successful samples."""
    directory = Path(directory)
    invalid = []
    samples = {}
    planned = read_tsv(directory / "plan.tsv")
    status_rows = read_tsv(directory / "status.tsv")
    status = {}
    fixture_id = (directory / "fixture-id.txt").read_text().strip()
    if len(fixture_id) != 64 or any(c not in "0123456789abcdef" for c in fixture_id):
        raise ValueError("invalid provisioned fixture digest")
    required = {f"dev-cold-{pair}-{arm}-default": (arm, str(pair), "default")
                for pair in range(1, repeats + 1)
                for arm in (arms if pair % 2 else reversed(arms))}
    if diagnostics:
        required.update({f"dev-cold-1-{arm}-trace": (arm, "1", "trace")
                         for arm in ("candidate", "retained")})
    if [row["sample"] for row in planned] != list(required):
        invalid.append("plan order/matrix does not match requested alternating pairs")
    if [row["sample"] for row in status_rows] != list(required):
        invalid.append("actual status order/matrix does not match planned pairs")
    for entry in status_rows:
        label = entry["sample"]
        if label in status or label not in required:
            invalid.append(f"unexpected or duplicate status: {label}")
        status[label] = entry["status"]
    plans = {}
    counts = set()
    ceilings = set()
    for entry in planned:
        label = entry["sample"]
        if (label in plans or required.get(label) != (entry["arm"], entry["pair"], entry["mode"]) or
                entry["pipeline"] != "dev" or entry["scenario"] != "cold"):
            invalid.append(f"unexpected or duplicate plan: {label}")
            continue
        plans[label] = entry
        counts.add(int(entry["count"]))
        ceilings.add(int(entry["max_cpu"]))
    if len(counts) != 1 or not all(10 <= n <= 30 for n in counts) or len(ceilings) != 1 or min(ceilings, default=0) <= 0:
        invalid.append("inconsistent planned project counts or CPU ceilings")
    revision_rows = read_tsv(directory / "revisions.tsv")
    revisions = {row["arm"]: row for row in revision_rows}
    if len(revision_rows) != len(arms) or set(revisions) != set(arms):
        invalid.append("revision manifest does not match selected arms")
    released_available = True
    if "released" in arms:
        import hashlib
        patch = (directory / "released-cpu.patch").read_bytes()
        record = revisions.get("released", {})
        digest = hashlib.sha256(patch).hexdigest()
        if (record.get("revision") != "42394bd21764d507253a57b7815bc6df2a547053" or
                record.get("instrumentation") != f"instrumented:{digest}"):
            invalid.append("released comparator unavailable: unverified patch identity")
            released_available = False
        else:
            print(f"Released: instrumented 0.5 baseline {record['revision']}, patch sha256={digest}")
    for label in sorted(required):
        try:
            if label not in plans:
                raise ValueError("missing required plan")
            if label not in status:
                raise ValueError("missing required process status")
            samples[label] = focused_sample(directory, plans[label], fixture_id, status[label], reuse_inspector)
        except (OSError, ValueError, KeyError, TypeError, IndexError) as error:
            invalid.append(f"{label}: {error}")
    budgets_seen = {row["cpu_budgets"][0]["nominal_mcpu"] for row in samples.values()}
    if len(budgets_seen) > 1:
        invalid.append("effective CPU budget changed across focused samples")
    for arm in arms[1:]:
        if arm == "released" and not released_available:
            continue
        left, right, deltas, pair_budgets = [], [], [], []
        for pair in range(1, repeats + 1):
            a = samples.get(f"dev-cold-{pair}-candidate-default")
            b = samples.get(f"dev-cold-{pair}-{arm}-default")
            if not a or not b or identity(a) != identity(b) or a["cpu_budgets"] != b["cpu_budgets"]:
                invalid.append(f"dev/cold pair {pair} vs {arm}: missing or unequal identity/work/CPU budget")
                continue
            x, y = a["elapsed_ms"], b["elapsed_ms"]
            left.append(x)
            right.append(y)
            deltas.append(100 * (x / y - 1))
            pair_budgets.append(a["cpu_budgets"][0]["nominal_mcpu"])
        if len(set(pair_budgets)) > 1:
            invalid.append(f"dev/cold vs {arm}: effective CPU changed between pairs")
            continue
        if len(left) == repeats:
            delta = 100 * (median(left) / median(right) - 1)
            print(f"dev/cold vs {arm}: n={repeats}, wall {median(left):.2f} vs {median(right):.2f} ms, "
                  f"range {min(left):.2f}..{max(left):.2f} vs {min(right):.2f}..{max(right):.2f}, "
                  f"delta {delta:+.2f}%; pairs {deltas}")
            print(f"  verified explicit/effective CPU per pair: "
                  f"{[samples[f'dev-cold-{pair}-candidate-default']['cpu_budgets'][0] for pair in range(1, repeats + 1)]}")
    if diagnostics:
        for arm in ("candidate", "retained"):
            label = f"dev-cold-1-{arm}-trace"
            trace = samples.get(label)
            timed = samples.get(f"dev-cold-1-{arm}-default")
            try:
                if not trace or not timed or identity(trace) != identity(timed) or trace["cpu_budgets"] != timed["cpu_budgets"]:
                    raise ValueError("diagnostic does not match timing sample")
                if not profile(directory / f"{label}.json.events.ndjson", trace):
                    raise ValueError("incomplete trace")
            except (OSError, ValueError, KeyError, TypeError, IndexError) as error:
                invalid.append(f"{label}: {error}")
    for reason in invalid:
        print("REJECTED:", reason)
    print("SMOKE ONLY; not performance acceptance" if repeats == 1 else
          "Three-pair evidence only; not release qualification")
    return int(bool(invalid))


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
    try:
        if len(sys.argv) > 3:
            if sys.argv[3] != "--focused":
                raise ValueError("unknown report mode")
            arms = [arg for arg in sys.argv[4:] if arg not in ("--diagnostics", "--reuse-inspector")]
            if arms not in (["candidate", "retained"], ["candidate", "retained", "released"]):
                raise ValueError("invalid focused arms")
            repeats = int(sys.argv[2])
            if repeats not in (1, 3):
                raise ValueError("invalid focused pair count")
            sys.exit(focused_main(sys.argv[1], repeats, arms, "--diagnostics" in sys.argv[4:],
                                  "--reuse-inspector" in sys.argv[4:]))
        sys.exit(main(sys.argv[1], int(sys.argv[2])))
    except (OSError, ValueError, KeyError, TypeError, IndexError) as error:
        print(f"REJECTED: {error}", file=sys.stderr)
        sys.exit(1)
