#!/usr/bin/env python3
"""Retain checked burst runs and observations of the owned reader UDP socket."""
import argparse
import hashlib
import json
import os
import pathlib
import sys
import threading
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import benchmark
from compare_ddsz import fingerprints


def socket_row(port, inode=None):
    for line in pathlib.Path('/proc/net/udp').read_text().splitlines()[1:]:
        fields = line.split()
        if int(fields[1].split(':')[1], 16) != port:
            continue
        if inode is not None and fields[9] != inode:
            continue
        return fields
    return None


class Monitor:
    def __init__(self, pid, port):
        owned = set()
        for fd in pathlib.Path(f'/proc/{pid}/fd').iterdir():
            try:
                link = os.readlink(fd)
            except FileNotFoundError:
                continue
            if link.startswith('socket:['):
                owned.add(link[8:-1])
        row = socket_row(port)
        if row is None or row[9] not in owned:
            raise RuntimeError('reader UDP port is not owned by the receiver process')
        self.inode = row[9]
        self.port = port
        self.snapshots = []
        self.error = None
        self.done = threading.Event()
        self.thread = threading.Thread(target=self.run)
        self.observe()
        self.thread.start()

    def observe(self):
        row = socket_row(self.port, self.inode)
        if row is not None:
            self.snapshots.append({'time_ns': time.monotonic_ns(),
                                   'rx_queue': int(row[4].split(':')[1], 16),
                                   'drops': int(row[12])})

    def run(self):
        try:
            while not self.done.wait(0.01):
                self.observe()
        except Exception as error:
            self.error = repr(error)

    def finish(self):
        self.done.set()
        self.thread.join()
        return {'reader_port': self.port, 'reader_inode': self.inode,
                'monitor_error': self.error,
                'socket_drops': max(x['drops'] for x in self.snapshots),
                'max_rx_queue': max(x['rx_queue'] for x in self.snapshots),
                'snapshots': self.snapshots}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--before', type=pathlib.Path, required=True)
    parser.add_argument('--after', type=pathlib.Path, default=benchmark.ROOT)
    parser.add_argument('--domain', type=int, default=60)
    parser.add_argument('--count', type=int, default=20000)
    parser.add_argument('--payload', type=int, default=256)
    parser.add_argument('--reliable', action='store_true')
    parser.add_argument('--repeats', type=int, default=10)
    parser.add_argument('--output', type=pathlib.Path, required=True)
    args = parser.parse_args()
    roots = {'before': args.before.resolve(), 'after': args.after.resolve()}
    programs = {label: root / 'zig-out/bin/ddsz-protocol-bench'
                for label, root in roots.items()}
    cpus = (12, 13)
    if not set(cpus) <= os.sched_getaffinity(0):
        raise RuntimeError('benchmark CPUs unavailable')
    manifest = {'purpose': 'observe owned reader UDP drops; no injected loss',
                'count': args.count, 'payload': args.payload, 'batched': True, 'reliable': args.reliable,
                'cpus': cpus, 'repeats': args.repeats, 'poll_interval_ms': 10,
                'date': time.strftime('%Y-%m-%dT%H:%M:%S%z'),
                'monitor_sha256': hashlib.sha256(pathlib.Path(__file__).read_bytes()).hexdigest(),
                'variants': {label: {
                    'revision': benchmark.revision(root),
                    'source_sha256': fingerprints(root),
                    'binary_sha256': hashlib.sha256(programs[label].read_bytes()).hexdigest(),
                } for label, root in roots.items()}}
    rows = []
    logs = args.output.with_suffix('.logs')
    logs.mkdir(parents=True, exist_ok=True)

    def save():
        args.output.write_text(json.dumps({'manifest': manifest, 'attempts': rows}, indent=2) + '\n')

    original_ready = benchmark.ready
    try:
        for repeat in range(args.repeats):
            order = ('before', 'after') if repeat % 2 == 0 else ('after', 'before')
            for variant in order:
                monitor = None

                def ready(process, timeout):
                    nonlocal monitor
                    text = original_ready(process, timeout)
                    monitor = Monitor(process.pid, 7400 + args.domain * 250 + 13)
                    return text

                benchmark.ready = ready
                row = {'variant': variant, 'repeat': repeat, 'passed': False,
                       'app_poll': os.environ.get('DDSZ_BENCH_APP_POLL')}
                try:
                    row.update(benchmark.run_pair(programs, variant, variant, 'pub',
                        args.domain, args.count, args.payload, args.reliable,
                        True, cpus, logs, tag=f'r{repeat}'))
                    row['passed'] = True
                except Exception as error:
                    row['error'] = str(error)
                finally:
                    if monitor is not None:
                        row.update(monitor.finish())
                        if row['monitor_error']:
                            row['passed'] = False
                    rows.append(row)
                    save()
                    print(json.dumps({k: v for k, v in row.items() if k != 'snapshots'}), flush=True)
    finally:
        benchmark.ready = original_ready
        save()
    if any(not row['passed'] for row in rows):
        raise RuntimeError('burst run or socket observation failed; see ' + str(args.output))


if __name__ == '__main__':
    main()
