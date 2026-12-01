#!/usr/bin/env python3
"""Run one native workload; keep raw output and independent measurements.

Optional Linux process-tree PSS sampling adds overhead. Do not mix sampled
and unsampled wall measurements. Uses only Python's standard library.
"""
import argparse
import json
import math
import os
from pathlib import Path
import resource
import signal
import subprocess
import time


def descendants(root):
    children = {}
    for path in Path('/proc').iterdir():
        if not path.name.isdecimal():
            continue
        try:
            fields = (path / 'stat').read_text().rsplit(')', 1)[1].split()
            parent = int(fields[1])
            children.setdefault(parent, []).append(int(path.name))
        except (OSError, ValueError, IndexError):
            continue
    pending = [root]
    seen = set()
    while pending:
        pid = pending.pop()
        if pid not in seen:
            seen.add(pid)
            pending.extend(children.get(pid, []))
    return seen


def pss_kib(root):
    total = count = missing = 0
    for pid in descendants(root):
        try:
            with open(f'/proc/{pid}/smaps_rollup', encoding='ascii') as handle:
                for line in handle:
                    if line.startswith('Pss:'):
                        total += int(line.split()[1])
                        count += 1
                        break
                else:
                    missing += 1
        except (OSError, ValueError):
            missing += 1
    return total, count, missing


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True,
                        help='new file stem for .json and .log')
    parser.add_argument('--cwd', type=Path, default=Path.cwd())
    parser.add_argument('--timeout', type=float, default=300.0,
                        help='finite workload watchdog in seconds (default 300)')
    parser.add_argument('--pss-interval', type=float, default=None,
                        help='sample Linux process-tree PSS every N seconds')
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command
    if command[:1] == ['--']:
        command = command[1:]
    if not command:
        parser.error('supply a command after --')
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error('timeout must be finite and positive')
    if args.pss_interval is not None:
        if (not math.isfinite(args.pss_interval) or args.pss_interval <= 0
                or not Path('/proc/self/smaps_rollup').exists()):
            parser.error('PSS sampling requires Linux smaps_rollup and a positive interval')
    log_path = Path(str(args.output) + '.log')
    json_path = Path(str(args.output) + '.json')
    if log_path.exists() or json_path.exists():
        parser.error('output stem already exists')
    log_path.parent.mkdir(parents=True, exist_ok=True)
    samples = []
    peak = None
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    started = time.monotonic()
    timed_out = False
    deadline = started + args.timeout
    with log_path.open('xb') as log:
        with subprocess.Popen(command, cwd=args.cwd, stdin=subprocess.DEVNULL,
                              stdout=log, stderr=subprocess.STDOUT,
                              start_new_session=True) as child:
            try:
                while child.poll() is None:
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        timed_out = True
                        break
                    interval = remaining
                    if args.pss_interval is not None:
                        t = time.monotonic() - started
                        total, count, missing = pss_kib(child.pid)
                        samples.append({'seconds': t, 'pss_kib': total,
                                        'read': count, 'missing': missing})
                        if count:
                            peak = max(peak or 0, total)
                        interval = min(args.pss_interval, max(0, deadline - time.monotonic()))
                    try:
                        child.wait(timeout=interval)
                    except subprocess.TimeoutExpired:
                        continue
            finally:
                if child.poll() is None or timed_out:
                    try:
                        os.killpg(child.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
            code = child.wait()
    elapsed = time.monotonic() - started
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    result = {'command': command, 'cwd': str(args.cwd.resolve()), 'host': list(os.uname()),
              'exit_code': code, 'wall_seconds': elapsed,
              'stdin': 'devnull', 'timeout_seconds': args.timeout, 'timed_out': timed_out,
              'child_user_seconds': after.ru_utime - before.ru_utime,
              'child_system_seconds': after.ru_stime - before.ru_stime,
              'pss_interval': args.pss_interval, 'sampled_peak_pss_kib': peak,
              'pss_samples': samples, 'log': str(log_path)}
    with json_path.open('x', encoding='utf-8') as handle:
        json.dump(result, handle, indent=2)
        handle.write('\n')
    print(json_path)
    return 124 if timed_out else (code if code >= 0 else 128 - code)


if __name__ == '__main__':
    raise SystemExit(main())
