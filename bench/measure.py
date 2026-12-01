#!/usr/bin/env python3
"""Run one native workload; keep raw output and independent measurements.

Optional Linux process-tree PSS sampling adds overhead. Do not mix sampled
and unsampled wall measurements. Uses only Python's standard library.
"""
import argparse
import json
import os
from pathlib import Path
import resource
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
    parser.add_argument('--pss-interval', type=float, default=None,
                        help='sample Linux process-tree PSS every N seconds')
    parser.add_argument('command', nargs=argparse.REMAINDER)
    args = parser.parse_args()
    command = args.command
    if command[:1] == ['--']:
        command = command[1:]
    if not command:
        parser.error('supply a command after --')
    if args.pss_interval is not None:
        if args.pss_interval <= 0 or not Path('/proc/self/smaps_rollup').exists():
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
    with log_path.open('xb') as log:
        with subprocess.Popen(command, cwd=args.cwd, stdout=log, stderr=subprocess.STDOUT) as child:
            if args.pss_interval is None:
                code = child.wait()
            else:
                while child.poll() is None:
                    t = time.monotonic() - started
                    total, count, missing = pss_kib(child.pid)
                    samples.append({'seconds': t, 'pss_kib': total, 'read': count, 'missing': missing})
                    if count:
                        peak = max(peak or 0, total)
                    try:
                        child.wait(timeout=args.pss_interval)
                    except subprocess.TimeoutExpired:
                        continue
                code = child.wait()
    elapsed = time.monotonic() - started
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    result = {'command': command, 'cwd': str(args.cwd.resolve()), 'host': list(os.uname()),
              'exit_code': code, 'wall_seconds': elapsed,
              'child_user_seconds': after.ru_utime - before.ru_utime,
              'child_system_seconds': after.ru_stime - before.ru_stime,
              'pss_interval': args.pss_interval, 'sampled_peak_pss_kib': peak,
              'pss_samples': samples, 'log': str(log_path)}
    with json_path.open('x', encoding='utf-8') as handle:
        json.dump(result, handle, indent=2)
        handle.write('\n')
    print(json_path)
    return code if code >= 0 else 128 - code


if __name__ == '__main__':
    raise SystemExit(main())
