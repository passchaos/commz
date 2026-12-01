#!/usr/bin/env python3
"""Check full cross-engine delivery with deterministic ddsz packet loss."""
import argparse
import hashlib
import json
import os
import pathlib
import platform
import time

from benchmark import ROOT, build_info, revision, run_pair, shared_libraries
from compare_ddsz import fingerprints


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--before', type=pathlib.Path, required=True)
    parser.add_argument('--after', type=pathlib.Path, default=ROOT)
    parser.add_argument('--build-dir', type=pathlib.Path, default=pathlib.Path('/tmp/ddsz-protocol-bench'))
    parser.add_argument('--count', type=int, default=1000)
    parser.add_argument('--fragmented-count', type=int, default=128)
    parser.add_argument('--repeats', type=int, default=1)
    parser.add_argument('--fragmented-only', action='store_true')
    parser.add_argument('--drop-every', type=int, default=3)
    parser.add_argument('--domain', type=int, default=212)
    parser.add_argument('--cpus', default='12,13')
    parser.add_argument('--output', type=pathlib.Path, required=True)
    args = parser.parse_args()
    cpus = tuple(map(int, args.cpus.split(',')))
    if len(cpus) != 2 or len(set(cpus)) != 2 or not set(cpus) <= os.sched_getaffinity(0):
        raise RuntimeError('two available distinct CPUs required')
    if args.drop_every < 2:
        raise RuntimeError('drop-every must leave some outgoing packets deliverable')
    if args.repeats < 1 or min(args.count, args.fragmented_count) < 1:
        raise RuntimeError('positive sample counts and repeats required')
    if not 0 <= args.domain <= 232:
        raise RuntimeError('domain must fit the standard UDP port mapping')
    roots = {'before': args.before.resolve(), 'after': args.after.resolve()}
    programs = {label: root / 'zig-out/bin/ddsz-protocol-bench' for label, root in roots.items()}
    programs.update({engine: args.build_dir / (engine + '-protocol') for engine in ('fastdds', 'cyclone')})
    modes = {label: build_info(programs[label]) for label in roots}
    if any(info['library_mode'] != 'ReleaseFast' or info['adapter_mode'] != 'ReleaseFast' for info in modes.values()):
        raise RuntimeError('both variants require ReleaseFast libraries and adapters')
    manifest = {
        'date': time.strftime('%Y-%m-%dT%H:%M:%S%z'),
        'uname': platform.uname()._asdict(), 'cpus': cpus,
        'drop_every_n': args.drop_every,
        'repeats': args.repeats, 'fragmented_only': args.fragmented_only,
        'loss_hook': 'ddsz Config.drop_every_n; outgoing user DATA/control packets',
        'transport': 'UDPv4 loopback; shared memory and data sharing disabled',
        'purpose': 'full reliable recovery correctness; no performance claim',
        'variants': {label: {'revision': revision(root), 'build': modes[label],
                            'source_sha256': fingerprints(root)} for label, root in roots.items()},
        'binary_sha256': {label: hashlib.sha256(program.read_bytes()).hexdigest() for label, program in programs.items()},
        'shared_library_sha256': shared_libraries(programs),
    }
    rows = []
    logs = args.output.with_suffix('.logs')
    logs.mkdir(parents=True, exist_ok=True)

    def save():
        args.output.write_text(json.dumps({'manifest': manifest, 'attempts': rows}, indent=2) + '\n')

    try:
        index = 0
        workloads = ((65536, args.fragmented_count),) if args.fragmented_only else (
            (256, args.count), (65536, args.fragmented_count))
        for repeat in range(args.repeats):
            variants = list(roots)
            peers = ['fastdds', 'cyclone']
            if repeat % 2:
                variants.reverse()
                peers.reverse()
            tag = 'loss' if args.repeats == 1 else f'loss-r{repeat}'
            for payload, count in workloads:
                for peer in peers:
                    for variant in variants:
                        domain = args.domain + index % (233 - args.domain)
                        index += 1
                        try:
                            row = run_pair(programs, variant, peer, 'pub', domain, count,
                                           payload, True, False, cpus, logs,
                                           tag=tag, tx_extra=(str(args.drop_every),))
                            row['passed'] = True
                        except Exception as error:
                            row = {'tx': variant, 'rx': peer, 'payload': payload, 'count': count,
                                   'passed': False, 'error': str(error),
                                   'logs': f'{domain}-{variant}-{peer}-pub-{payload}-1-0-{tag}'}
                        row['repeat'] = repeat
                        rows.append(row)
                        save()
                        print(json.dumps(row), flush=True)
    finally:
        save()
    if any(not row['passed'] for row in rows if row['tx'] == 'after'):
        raise RuntimeError('corrected-library recovery failed; see ' + str(args.output))


if __name__ == '__main__':
    main()
