#!/usr/bin/env python3
"""Run a single sample in a delegated private v2 scope, never reset shared stats."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def read(scope, name):
    try:
        return (scope / name).read_text().strip()
    except FileNotFoundError:
        return None


def numbers(text):
    return {k: int(v) for k, v in (line.split() for line in text.splitlines())}


def snapshot(scope):
    return {name: read(scope, name) for name in (
        "memory.current", "memory.swap.current", "memory.swap.peak", "memory.events",
        "memory.swap.events", "cpu.stat", "cpu.max", "cpuset.cpus.effective",
        "memory.max", "memory.swap.max", "memory.pressure", "cpu.pressure",
        "cgroup.procs", "cgroup.events", "pids.current")}


def wait_file(path, proc, deadline):
    while not path.exists():
        if proc.poll() is not None:
            raise RuntimeError(f"workload exited {proc.returncode} before {path.name}")
        if time.monotonic() >= deadline:
            raise TimeoutError(f"waiting for {path.name}")
        time.sleep(0.005)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--parent", default=os.environ.get("BLITZ_CGROUP_PARENT"))
    parser.add_argument("--output", required=True)
    parser.add_argument("--timeout", type=int, default=7200)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    output = Path(args.output).resolve()
    output.parent.mkdir(parents=True, exist_ok=True)
    result = {"schema": "blitz-private-cgroup-v1", "valid": False}
    scope = None
    proc = None
    fd = None
    status = 1
    try:
        if not args.parent:
            raise NotImplementedError("set BLITZ_CGROUP_PARENT to a delegated writable v2 directory")
        parent = Path(args.parent).resolve()
        if not (parent / "cgroup.controllers").is_file():
            raise NotImplementedError("not a cgroup v2 directory")
        scope = parent / f"blitz-sample-{os.getpid()}-{time.monotonic_ns()}"
        try:
            scope.mkdir()
            fd = os.open(scope / "memory.peak", os.O_RDWR)
            os.write(fd, b"0\n")
        except OSError as error:
            raise NotImplementedError(f"private resettable memory.peak unavailable: {error}") from error
        with tempfile.TemporaryDirectory(prefix="blitz-measure-") as channel:
            channel = Path(channel)
            command = args.command[1:] if args.command[:1] == ["--"] else args.command
            if args.self_test:
                # Keep touched pages alive at return, then free before proof.
                command = [sys.executable, "-c", """
import os,time,pathlib
p=pathlib.Path(os.environ['BLITZ_MEASURE_CHANNEL'])
(p/'ready').write_text(str(os.getpid()))
while not (p/'go').exists(): time.sleep(.005)
a=bytearray(64*1024*1024)
for i in range(0,len(a),4096): a[i]=1
(p/'returned').write_text('returned')
while not (p/'measured').exists(): time.sleep(.005)
"""]
            if not command:
                raise ValueError("provide -- command or --self-test")
            env = dict(os.environ, BLITZ_MEASURE_CHANNEL=str(channel))
            # The shell writes its own PID before exec; all descendants inherit
            # membership. It never modifies a global or shared cgroup setting.
            proc = subprocess.Popen(["bash", "-c", 'echo $$ > "$1/cgroup.procs" || exit 77; shift; exec "$@"',
                                     "blitz-scope", str(scope), *command], env=env)
            deadline = time.monotonic() + args.timeout
            wait_file(channel / "ready", proc, deadline)
            workload_pid = (channel / "ready").read_text().strip()
            before = snapshot(scope)
            if workload_pid not in before["cgroup.procs"].splitlines():
                raise RuntimeError("public API parent not in private scope")
            os.lseek(fd, 0, os.SEEK_SET)
            os.write(fd, b"0\n")
            os.lseek(fd, 0, os.SEEK_SET)
            reset_peak = int(os.read(fd, 128))
            (channel / "go").touch()
            wait_file(channel / "returned", proc, deadline)
            os.lseek(fd, 0, os.SEEK_SET)
            peak = int(os.read(fd, 128))
            after = snapshot(scope)
            (channel / "measured").touch()
            rc = proc.wait(timeout=max(1, deadline - time.monotonic()))
            for _ in range(100):
                if read(scope, "cgroup.events") == "populated 0\nfrozen 0":
                    break
                time.sleep(.02)
            final = snapshot(scope)
            populated = numbers(final["cgroup.events"])["populated"]
            events = {k: v - numbers(before["memory.events"]).get(k, 0)
                      for k, v in numbers(after["memory.events"]).items()}
            cpu = {k: v - numbers(before["cpu.stat"]).get(k, 0)
                   for k, v in numbers(after["cpu.stat"]).items()}
            swap = [before["memory.swap.current"], after["memory.swap.current"], after["memory.swap.peak"]]
            no_swap = all(v is not None and int(v) == 0 for v in swap)
            valid = (rc == 0 and populated == 0 and no_swap and
                     not any(events.get(k, 0) for k in ("oom", "oom_kill", "oom_group_kill")) and
                     peak >= reset_peak and (not args.self_test or peak - reset_peak >= 48 * 1024**2))
            result.update(scope=str(scope), before=before, after=after, final=final,
                          reset_peak_bytes=reset_peak, peak_bytes=peak, cpu_delta=cpu,
                          memory_events_delta=events, returncode=rc, valid=valid,
                          workload_pid=workload_pid, self_test=args.self_test)
            status = 0 if valid else 1
    except NotImplementedError as error:
        result["unsupported"] = str(error)
        status = 77
    except (OSError, ValueError, RuntimeError, TimeoutError, subprocess.TimeoutExpired) as error:
        result["error"] = str(error)
    finally:
        if fd is not None:
            os.close(fd)
        if scope is not None and scope.exists():
            try:
                if numbers(read(scope, "cgroup.events"))["populated"]:
                    (scope / "cgroup.kill").write_text("1\n")
                if proc is not None and proc.poll() is None:
                    proc.wait(timeout=10)
                scope.rmdir()
            except (OSError, subprocess.TimeoutExpired) as error:
                result["cleanup_error"] = str(error)
                result["valid"] = False
                status = 1
        output.write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
        print(f"cgroup sample status={status} log={output}", file=sys.stderr)
    return status


if __name__ == "__main__":
    sys.exit(main())
