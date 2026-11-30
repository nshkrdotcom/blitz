"""Synthetic focused-report tests; no Mix or benchmark timing required."""
import contextlib
import csv
import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest

from lean_report import focused_main, interval_stats


class FocusedReportTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.arms = ["candidate", "retained"]
        self.pairs = 1
        self.diagnostics = False
        self.fixture = "a" * 64
        self.budget = [{"explicit_cpu_mcpu": 2000, "nominal_mcpu": 2000}]

    def tsv(self, name, header, rows):
        with (self.root / name).open("w", newline="") as file:
            writer = csv.writer(file, delimiter="\t")
            writer.writerow(header)
            writer.writerows(rows)

    def write(self, label, row):
        (self.root / f"{label}.json").write_text(json.dumps(row))

    def mutate(self, label, fun):
        row = json.loads((self.root / f"{label}.json").read_text())
        fun(row)
        self.write(label, row)

    def setup_matrix(self):
        projects = [f"apps/p{i:02d}" for i in range(10)]
        expected = sorted([p, task] for p in projects for task in ("compile", "test", "format", "credo"))
        (self.root / "fixture-id.txt").write_text(self.fixture + "\n")
        plan, status = [], []
        matrix = [(pair, arm, "default") for pair in range(1, self.pairs + 1)
                  for arm in (self.arms if pair % 2 else reversed(self.arms))]
        if self.diagnostics:
            matrix.extend((1, arm, "trace") for arm in self.arms[:2])
        for pair, arm, mode in matrix:
            label = f"dev-cold-{pair}-{arm}-{mode}"
            plan.append([label, arm, pair, "dev", "cold", mode, 10, 2])
            status.append([label, 0, 1])
            self.write(label, {
                "schema": "blitz-representative-v1", "sample": {
                    "arm": arm, "pair": pair, "pipeline": "dev", "fixture_id": self.fixture,
                    "requested_cpu": 2}, "scenario": "cold", "mode": mode, "count": 10,
                "cpu_budgets": self.budget, "cpu_detections": [] if arm == "released" else self.budget,
                "elapsed_ms": 1000, "projects": projects, "inputs": {"mix.exs": "hash"},
                "graph": {}, "error": None, "work_equivalent": True,
                "proof": dict(expected=expected, actual=expected, receipts_ok=True, results_ok=True,
                              stable_inputs=True, outputs=True, materialized=True, cpu_budget_ok=True,
                              selected=len(expected), skipped=0, evidence=True if arm == "candidate" else None),
                "receipts": [dict(project=p, argv=[t], cwd="/fixture/" + p, env={}, mix="/bin/mix",
                                  elixir="1.18", otp="27", schedulers=4, online=4) for p, t in expected],
                "actual_results": [dict(project_path=p, task=t, exit_code=0, status="passed",
                                        duration_ms=1, queue_wait_ms=1) for p, t in expected]})
        self.tsv("plan.tsv", ["sample", "arm", "pair", "pipeline", "scenario", "mode", "count", "max_cpu"], plan)
        self.tsv("status.tsv", ["sample", "status", "elapsed_seconds_including_setup"], status)
        revisions = [[arm, "deadbeef", "tree", "none"] for arm in self.arms]
        if "released" in self.arms:
            patch = b"test patch"
            (self.root / "released-cpu.patch").write_bytes(patch)
            revisions[-1] = ["released", "42394bd21764d507253a57b7815bc6df2a547053", "tree",
                             "instrumented:" + hashlib.sha256(patch).hexdigest()]
        self.tsv("revisions.tsv", ["arm", "revision", "tree", "instrumentation"], revisions)

    def report(self, reuse_inspector=False):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            code = focused_main(self.root, self.pairs, self.arms, self.diagnostics, reuse_inspector)
        return code, output.getvalue()

    def test_complete_alternating_matrix(self):
        self.pairs = 3
        self.setup_matrix()
        code, output = self.report()
        self.assertEqual(0, code, output)
        self.assertIn("n=3", output)

    def test_reuse_is_required_only_on_the_requested_arm(self):
        self.setup_matrix()
        self.mutate("dev-cold-1-candidate-default",
                    lambda row: row["sample"].update(reuse_inspector=True))
        self.assertEqual(1, self.report()[0])
        self.assertEqual(0, self.report(reuse_inspector=True)[0])
        self.mutate("dev-cold-1-retained-default",
                    lambda row: row["sample"].update(reuse_inspector=True))
        self.assertEqual(1, self.report(reuse_inspector=True)[0])

    def test_missing_required_status(self):
        self.setup_matrix()
        path = self.root / "status.tsv"
        path.write_text("\n".join(path.read_text().splitlines()[:-1]) + "\n")
        code, output = self.report()
        self.assertEqual(1, code)
        self.assertIn("missing required process status", output)

    def test_duplicate_status(self):
        self.setup_matrix()
        path = self.root / "status.tsv"
        with path.open("a") as file:
            file.write(path.read_text().splitlines()[1] + "\n")
        self.assertEqual(1, self.report()[0])

    def test_wrong_fixture_or_duplicate_receipt(self):
        self.setup_matrix()
        label = "dev-cold-1-retained-default"
        self.mutate(label, lambda r: r["sample"].update(fixture_id="b" * 64))
        self.assertEqual(1, self.report()[0])
        self.setup_matrix()
        self.mutate(label, lambda r: r["receipts"].append(r["receipts"][0]))
        self.assertEqual(1, self.report()[0])

    def test_cpu_mismatch_and_rediscovery(self):
        self.setup_matrix()
        label = "dev-cold-1-retained-default"
        different = [{"explicit_cpu_mcpu": 2000, "nominal_mcpu": 1000}]
        self.mutate(label, lambda r: r.update(cpu_budgets=different, cpu_detections=different))
        code, output = self.report()
        self.assertEqual(1, code)
        self.assertIn("CPU budget", output)
        self.setup_matrix()
        self.mutate(label, lambda r: r["cpu_detections"].append(r["cpu_detections"][0]))
        self.assertEqual(1, self.report()[0])

    def test_released_patch_identity_and_missing_arm(self):
        self.arms.append("released")
        self.setup_matrix()
        code, output = self.report()
        self.assertEqual(0, code, output)
        self.assertIn("instrumented 0.5", output)
        (self.root / "released-cpu.patch").write_text("changed")
        self.assertEqual(1, self.report()[0])
        self.setup_matrix()
        (self.root / "dev-cold-1-released-default.json").unlink()
        self.assertEqual(1, self.report()[0])

    def test_trace_is_separate_and_requires_completion(self):
        self.diagnostics = True
        self.setup_matrix()
        self.assertEqual(1, self.report()[0])
        for arm in self.arms:
            label = f"dev-cold-1-{arm}-trace"
            row = json.loads((self.root / f"{label}.json").read_text())
            events = []
            for i, _ in enumerate(row["proof"]["expected"]):
                start = i * 10
                if arm == "candidate":
                    events.append(dict(event="impact_job_submitted", at=start, fields=dict(item=i, phase="command")))
                events.append(dict(event="admitted", at=start + 1, fields=dict(item=i, kind="command")))
                event = "worker_released" if arm == "candidate" else "completed"
                events.append(dict(event=event, at=start + 3, fields=dict(item=i)))
            events.extend([dict(event="impact_metrics", at=500, fields={"planning_ms": 1}),
                           dict(event="run_finished", at=501, fields={"memory_probes": 1})])
            path = self.root / f"{label}.json.events.ndjson"
            path.write_text("\n".join(map(json.dumps, events)))
        code, output = self.report()
        self.assertEqual(0, code, output)
        self.assertIn("unavailable", output)
        path = self.root / "dev-cold-1-candidate-trace.json.events.ndjson"
        lines = path.read_text().splitlines()
        path.write_text("\n".join(lines[:2] + lines[3:]))
        self.assertEqual(1, self.report()[0])

    def test_overlap(self):
        self.assertEqual((15, 20, 2), interval_stats([(0, 10), (5, 15)]))
        self.assertEqual((10, 10, 1), interval_stats([(0, 5), (5, 10)]))
        self.assertEqual((0, 0, 0), interval_stats([]))


if __name__ == "__main__":
    unittest.main()
