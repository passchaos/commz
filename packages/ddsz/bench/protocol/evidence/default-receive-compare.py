#!/usr/bin/env python3
"""Alternate frozen and current binaries with each library's own defaults."""
import hashlib
import json
import os
import pathlib
import sys
import time

ROOT = pathlib.Path('/nav_env/project-z/ddsz')
sys.path.insert(0, str(ROOT / 'bench/protocol'))
from benchmark import run_pair, revision, build_info  # noqa: E402
from compare_ddsz import fingerprints  # noqa: E402

BEFORE = pathlib.Path('/nav_env/project-z/ddsz-reactor-spin-before')
PROGRAMS = {'before': BEFORE / 'zig-out/bin/ddsz-protocol-bench',
            'after': ROOT / 'zig-out/bin/ddsz-protocol-bench'}
EVIDENCE = ROOT / 'bench/protocol/evidence'
MODE = os.environ.get('PROBE_MODE', '')


def main():
    output = pathlib.Path(sys.argv[1])
    repeats = int(sys.argv[2]) if len(sys.argv) > 2 else 5
    logs = output.with_suffix('.logs')
    logs.mkdir(parents=True, exist_ok=True)
    manifest = {
        'date': time.strftime('%Y-%m-%dT%H:%M:%S%z'),
        'mode_override': MODE or None,
        'cpus': [12, 13], 'count': 20000, 'latency_count': 500,
        'payload': 256, 'repeats': repeats,
        'receive_buffer_bytes': 4 * 1024 * 1024,
        'transport': 'UDPv4 loopback; shared memory and data sharing disabled',
        'variants': {label: {
            'revision': revision(root),
            'source_sha256': fingerprints(root),
            'binary_sha256': hashlib.sha256(PROGRAMS[label].read_bytes()).hexdigest(),
            'build': build_info(PROGRAMS[label]),
        } for label, root in (('before', BEFORE), ('after', ROOT))},
    }
    rows = []

    def save():
        output.write_text(json.dumps({'manifest': manifest, 'attempts': rows},
                                     indent=2) + '\n')

    try:
        for repeat in range(repeats):
            for role in ('ping', 'pub'):
                count = 500 if role == 'ping' else 20000
                for reliable in (False, True):
                    for batched in ((False,) if role == 'ping' else (False, True)):
                        for variant in (('before', 'after') if repeat % 2 == 0
                                        else ('after', 'before')):
                            row = {'variant': variant, 'repeat': repeat,
                                   'workload': role, 'passed': False}
                            try:
                                row.update(run_pair(
                                    PROGRAMS, variant, variant, role, 92,
                                    count, 256, reliable, batched, (12, 13),
                                    logs, tag=f'r{repeat}'))
                                row['passed'] = True
                            except Exception as error:
                                row['error'] = str(error)
                            rows.append(row)
                            save()
                            print(json.dumps({k: v for k, v in row.items()
                                              if k not in ('sender', 'receiver')}),
                                  flush=True)
    finally:
        save()
    if any(not row['passed'] for row in rows):
        raise RuntimeError('comparison failed; see ' + str(output))


if __name__ == '__main__':
    main()
