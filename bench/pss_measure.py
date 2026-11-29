#!/usr/bin/env python3
"""Sample Linux PSS for a benchmark process and its descendants."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time


INTERVAL = 0.025


def process_parents():
    parents = {}
    for entry in Path("/proc").iterdir():
        if not entry.name.isdecimal():
            continue
        try:
            # comm can contain spaces and parentheses.
            state, parent, *_ = (entry / "stat").read_bytes().rsplit(b")", 1)[1].split()
            if state != b"Z":
                parents.setdefault(int(parent), []).append(int(entry.name))
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            continue
    return parents


def sample(root):
    parents = process_parents()
    pending = [root]
    total = read = missing = 0
    while pending:
        pid = pending.pop()
        pending.extend(parents.get(pid, ()))
        try:
            with open(f"/proc/{pid}/smaps_rollup", "rb") as rollup:
                pss = next((line for line in rollup if line.startswith(b"Pss:")), None)
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            pss = None
        if pss is None:
            missing += 1
        else:
            read += 1
            total += int(pss.split()[1]) * 1024
    return {"pss_bytes": total, "processes": read, "missing": missing}


def wait_ready(path, process):
    while not path.is_file():
        if process.poll() is not None:
            return False
        time.sleep(INTERVAL)
    return True


def measure(process, channel, result):
    if not wait_ready(channel / "ready", process):
        return process.returncode or 1

    root = int((channel / "ready").read_text())
    if root != process.pid:
        raise RuntimeError("measurement PID does not match launched process")

    result["baseline"] = sample(root)
    (channel / "go").touch()
    peak = None
    samples = missed = 0
    while not (channel / "returned").is_file() and process.poll() is None:
        start = time.monotonic()
        reading = sample(root)
        missed += reading["missing"]
        if reading["processes"]:
            samples += 1
            if peak is None or reading["pss_bytes"] > peak["pss_bytes"]:
                peak = reading
        time.sleep(max(0, INTERVAL - (time.monotonic() - start)))

    result.update(samples=samples, missing_process_reads=missed, peak=peak)
    (channel / "measured").touch()
    return process.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("provide a benchmark command")

    result = {"schema": "blitz-sampled-pss-v1", "interval_ms": int(INTERVAL * 1000)}
    status = 1
    with tempfile.TemporaryDirectory(prefix="blitz-pss-") as directory:
        channel = Path(directory)
        env = dict(os.environ, BLITZ_MEASURE_CHANNEL=directory)
        process = subprocess.Popen(command, env=env)
        try:
            status = measure(process, channel, result)
        except (OSError, ValueError, RuntimeError) as error:
            result["error"] = str(error)
            # Keep the benchmark's handshake from blocking after sampler errors.
            (channel / "go").touch()
            (channel / "measured").touch()
            process.wait()
        finally:
            result["returncode"] = status
            args.output.write_text(json.dumps(result, indent=2) + "\n")
    return status


if __name__ == "__main__":
    raise SystemExit(main())
