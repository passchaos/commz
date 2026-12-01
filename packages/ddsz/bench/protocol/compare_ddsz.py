#!/usr/bin/env python3
"""Alternate checked ddsz binaries without changing the transport workload."""
import argparse
import hashlib
import json
import os
import pathlib
import platform
import time

from benchmark import ROOT, revision, run_pair


def fingerprints(root):
    files = sorted((root / 'src').rglob('*.zig'))
    files += sorted(p for p in (root / 'bench/protocol').glob('*')
                    if p.is_file() and p.suffix in ('.zig', '.cpp', '.hpp', '.idl', '.py', '.txt'))
    files += [root / 'build.zig', root / 'build.zig.zon']
    return {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in files}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--before', type=pathlib.Path, required=True,
                        help='baseline checkout with built zig-out/bin/ddsz-protocol-bench')
    parser.add_argument('--after', type=pathlib.Path, default=ROOT)
    parser.add_argument('--cpus', default='12,13')
    parser.add_argument('--count', type=int, default=50000)
    parser.add_argument('--payload', type=int, default=256)
    parser.add_argument('--repeats', type=int, default=5)
    parser.add_argument('--domain', type=int, default=205)
    parser.add_argument('--output', type=pathlib.Path, required=True)
    args = parser.parse_args()
    cpus = tuple(map(int, args.cpus.split(',')))
    if len(cpus) != 2 or len(set(cpus)) != 2 or not set(cpus) <= os.sched_getaffinity(0):
        raise RuntimeError('two available distinct CPUs required')
    programs = {label: root.resolve() / 'zig-out/bin/ddsz-protocol-bench'
                for label, root in (('before', args.before), ('after', args.after))}
    manifest = {
        'date': time.strftime('%Y-%m-%dT%H:%M:%S%z'),
        'uname': platform.uname()._asdict(), 'cpus': cpus, 'load': os.getloadavg(),
        'count': args.count, 'payload': args.payload, 'repeats': args.repeats,
        'reliable': True, 'burst': 32,
        'transport': 'UDPv4 loopback; same workload and background-thread topology',
        'variants': {label: {
            'revision': revision(root),
            'binary_sha256': hashlib.sha256(programs[label].read_bytes()).hexdigest(),
            'source_sha256': fingerprints(root.resolve()),
        } for label, root in (('before', args.before), ('after', args.after))},
    }
    rows = []
    logs = args.output.with_suffix('.logs')
    logs.mkdir(parents=True, exist_ok=True)

    def save():
        args.output.write_text(json.dumps({'manifest': manifest, 'runs': rows}, indent=2) + '\n')

    try:
        for repeat in range(args.repeats):
            order = ('before', 'after') if repeat % 2 == 0 else ('after', 'before')
            for batched in (False, True):
                for variant in order:
                    row = run_pair(programs, variant, variant, 'pub', args.domain,
                                   args.count, args.payload, True, batched, cpus, logs,
                                   tag=f'r{repeat}')
                    row['repeat'] = repeat
                    rows.append(row)
                    save()
                    print(json.dumps(row), flush=True)
    finally:
        save()


if __name__ == '__main__':
    main()
