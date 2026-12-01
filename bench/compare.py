import collections
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import time

work = Path(sys.argv[1]).resolve()
baseline, candidate = sys.argv[2:4]
arms = ("release", "candidate")
modes = (
    "raw_default",
    "raw_budget",
    "ordinary_default",
    "ordinary_budget",
    "acquisition",
    "impact",
    "impact_dynamic",
)
median = statistics.median
measure = work / "measure.py"
driver = work / "driver.exs"

(work / "fixtures").mkdir()
(work / "measurements").mkdir()


def say(message):
    print(message, flush=True)


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def git(path, *args):
    return subprocess.check_output(
        ["git", "-C", str(path), *args],
        stderr=subprocess.STDOUT,
        stdin=subprocess.DEVNULL,
        text=True,
        timeout=15,
    ).strip()


def project(path, name, deps="[]", dynamic=False):
    path.mkdir(parents=True)
    (path / "lib").mkdir()
    module = "Bench" + "".join(x.capitalize() for x in name.split("_"))
    app = name if name in ("shared", "fixture_dep") else "bench_" + name
    version = 'Enum.join(["0", "1", "0"], ".")' if dynamic else '"0.1.0"'

    (path / "mix.exs").write_text(
        f"defmodule {module}.MixProject do\n"
        "  use Mix.Project\n"
        f"  def project, do: [app: :{app}, version: {version}, deps: {deps}]\n"
        "end\n"
    )

    (path / "lib" / f"{name}.ex").write_text(
        f"defmodule {module} do\n"
        f'  IO.puts("BENCH_LAUNCH_{name}")\n'
        "  def value, do: :initial\n"
        "end\n"
    )


def init_fixture(path):
    (path / ".gitignore").write_text(
        "_build/\ndeps/\n.blitz/\nerl_crash.dump\n"
    )

    git(path, "init", "--quiet")
    git(path, "add", ".")
    git(
        path,
        "-c", "user.name=Blitz benchmark",
        "-c", "user.email=benchmark@example.invalid",
        "-c", "commit.gpgsign=false",
        "-c", "core.hooksPath=/dev/null",
        "commit", "--quiet", "-m", "Benchmark fixture",
    )

    require(not git(path, "status", "--porcelain"), "Dirty fixture template")
    return git(path, "rev-parse", "HEAD")


templates = {}

for mode in ("literal", "dynamic"):
    template = work / f"template-{mode}"
    template.mkdir()

    for name in ("a", "b", "c", "shared"):
        deps = '[{:shared, path: "../shared"}]' if name in ("a", "b") else "[]"

        project(
            template / name,
            name,
            deps,
            dynamic=(mode == "dynamic" and name == "c"),
        )

    templates[mode] = template
    say(f"{mode} fixture: {init_fixture(template)}")

origin = work / "dependency-origin"
project(origin, "fixture_dep")
pinned = init_fixture(origin)

acquisition = work / "template-acquisition"
acquisition.mkdir()

deps = (
    '[{:fixture_dep, git: "'
    + origin.as_uri()
    + '", ref: "'
    + pinned
    + '"}]'
)

project(acquisition / "a", "a", deps)

say(f"Pinned local dependency: {pinned}")
say("Preparing acquisition lockfile outside timed samples")

subprocess.run(
    [
        sys.executable, str(measure),
        "--cwd", str(acquisition / "a"),
        "--output", str(work / "acquisition-setup"),
        "--timeout", "90",
        "--", "mix", "deps.get",
    ],
    env=dict(os.environ, MIX_ENV="dev"),
    check=True,
    timeout=105,
)

require((acquisition / "a" / "mix.lock").is_file(), "Missing seeded lock")
require(
    git(acquisition / "a" / "deps" / "fixture_dep", "rev-parse", "HEAD") == pinned,
    "Wrong seeded dependency",
)

for name in ("deps", "_build"):
    path = acquisition / "a" / name
    if path.exists():
        shutil.rmtree(path)

templates["acquisition"] = acquisition
say(f"Acquisition fixture: {init_fixture(acquisition)}")


def expected_phases(mode):
    if mode.startswith("raw"):
        return {"raw": "100"}
    if mode.startswith("ordinary"):
        return {"workspace": "3"}
    if mode == "acquisition":
        return {"acquisition": "pinned"}
    return {
        "cold": "3/0",
        "warm": "0/3",
        "dirty": "2/1",
        "forced": "3/0",
        "aba": "0/3",
    }


def verify_markers(log, phase, expected):
    section = log.split(f"BENCH_BEGIN {phase}\n", 1)[1]
    section = section.split(f"BENCH_TIME {phase} ", 1)[0]

    found = collections.Counter(
        re.findall(r"BENCH_LAUNCH_([abc])\b", section)
    )

    require(
        found == collections.Counter(expected),
        f"{phase}: compile markers {dict(found)}, expected {expected}",
    )


def sample(arm, mode, number):
    name = f"{arm}-{mode}-{number}"
    stem = work / "measurements" / name
    fixture = work / "fixtures" / name

    template = (
        "acquisition" if mode == "acquisition"
        else "dynamic" if mode == "impact_dynamic"
        else "literal"
    )

    if not mode.startswith("raw"):
        shutil.copytree(templates[template], fixture)

    env = dict(
        os.environ,
        BLITZ_BENCH_MODE="impact" if mode == "impact_dynamic" else mode,
        BLITZ_FIXTURE=str(fixture),
        BLITZ_FIXTURE_REV=pinned,
    )

    say(f"  Running {name}")
    started = time.monotonic()

    try:
        subprocess.run(
            [
                sys.executable, str(measure),
                "--cwd", str(work / arm),
                "--output", str(stem),
                "--timeout", "180",
                "--", "mix", "run", "--no-start", "--no-compile", str(driver),
            ],
            env=env,
            check=True,
            timeout=195,
            stdout=subprocess.DEVNULL,
        )

        result = json.loads(stem.with_suffix(".json").read_text())
        log = stem.with_suffix(".log").read_text(errors="replace")
        log = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", log)

        require(result["exit_code"] == 0, "Nonzero workload exit")
        require(not result["timed_out"], "Watchdog expired")
        require(result["pss_interval"] is None, "Unexpected memory sampling")

        timings = re.findall(r"^BENCH_TIME (\w+) (\d+)$", log, re.M)
        proofs = re.findall(r"^BENCH_PROOF (\w+) (\S+)$", log, re.M)
        expected = expected_phases(mode)

        require(
            len(timings) == len(expected) and
            set(key for key, _ in timings) == set(expected),
            f"Unexpected timing records: {timings}",
        )

        require(
            len(proofs) == len(expected) and dict(proofs) == expected,
            f"Unexpected work proofs: {proofs}",
        )

        if mode.startswith("impact"):
            for phase, executed in {
                "cold": "abc",
                "warm": "",
                "dirty": "ab",
                "forced": "abc",
                "aba": "",
            }.items():
                verify_markers(log, phase, executed)

        elif mode == "ordinary_default":
            verify_markers(log, "workspace", "abc")

        elif mode == "acquisition":
            verify_markers(log, "acquisition", "a")
            require("BENCH_LAUNCH_fixture_dep" in log, "Dependency not compiled")

        if not mode.startswith("raw"):
            names = ("a",) if mode == "acquisition" else ("a", "b", "c")

            for project_name in names:
                beams = list(
                    (fixture / project_name / "_build").rglob(
                        f"Elixir.Bench{project_name.upper()}.beam"
                    )
                )
                require(bool(beams), f"Missing actual {project_name} BEAM")

        result["phase_ms"] = {
            key: int(value) / 1000 for key, value in timings
        }

        say(
            f"  PASS {name}: "
            + " ".join(f"{k}={v:.3f}ms" for k, v in result["phase_ms"].items())
            + f"; elapsed={time.monotonic()-started:.2f}s"
        )

        return result

    except Exception:
        log_file = stem.with_suffix(".log")
        if log_file.exists():
            say("\n".join(log_file.read_text(errors="replace").splitlines()[-45:]))
        raise


summary = {
    "baseline": baseline,
    "candidate": candidate,
    "pairs": 7,
    "scenarios": {},
}

accepted = 0

for mode in modes:
    say(f"\n--- {mode} ---")

    try:
        # Warmups validate both revisions but do not enter the statistics.
        for arm in arms:
            sample(arm, mode, "warmup")

        samples = {arm: [] for arm in arms}

        for number in range(1, 8):
            order = arms if number % 2 else arms[::-1]

            for arm in order:
                samples[arm].append(sample(arm, mode, number))

        rows = []

        for phase in expected_phases(mode):
            old = [r["phase_ms"][phase] for r in samples["release"]]
            new = [r["phase_ms"][phase] for r in samples["candidate"]]

            change = 100 * (median(b / a for a, b in zip(old, new)) - 1)

            row = {
                "phase": phase,
                "release_ms": median(old),
                "candidate_ms": median(new),
                "paired_change_percent": change,
                "release_samples_ms": old,
                "candidate_samples_ms": new,
            }
            rows.append(row)

            say(
                f"{mode}/{phase}: {median(old):.3f} -> {median(new):.3f} ms; "
                f"paired median change={change:+.1f}%"
            )
            say(
                f"  ranges: {min(old):.3f}-{max(old):.3f} / "
                f"{min(new):.3f}-{max(new):.3f} ms"
            )

        process = {}

        for arm in arms:
            measurements = samples[arm]
            wall = median(r["wall_seconds"] for r in measurements)
            cpu = median(
                r["child_user_seconds"] + r["child_system_seconds"]
                for r in measurements
            )

            process[arm] = {"wall_seconds": wall, "cpu_seconds": cpu}
            say(f"  {arm}: median process wall={wall:.4f}s CPU={cpu:.4f}s")

        summary["scenarios"][mode] = {
            "valid_pairs": 7,
            "phases": rows,
            "process": process,
        }

        accepted += 14

    except Exception as error:
        summary["scenarios"][mode] = {"invalid": str(error)}
        say(f"INVALID COMPARISON {mode}: {error}")

        # Preserve completed scenarios even when a later scenario fails.
        (work / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")

        if mode != "impact_dynamic":
            raise

    (work / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")

say("\n=== FINAL COMPARISON ===")
say(f"Accepted timing samples: {accepted}")

for mode, details in summary["scenarios"].items():
    if "invalid" in details:
        say(f"{mode}: not comparable ({details['invalid']})")
        continue

    for row in details["phases"]:
        say(
            f"{mode}/{row['phase']}: "
            f"{row['release_ms']:.3f} -> {row['candidate_ms']:.3f} ms "
            f"({row['paired_change_percent']:+.1f}%)"
        )

say("Warmups excluded; fixture construction and restoration untimed.")
say("No sampled memory claim in this comparison.")
say(f"Structured summary: {work / 'summary.json'}")
