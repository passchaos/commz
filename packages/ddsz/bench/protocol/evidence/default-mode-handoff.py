#!/usr/bin/env python3
"""Isolate which side's receive handoff dominates default-mode ping latency.

Runs ping-pong with independently selectable receive modes on the sender
(ping) and receiver (pong) processes. Payload, accounting, timeout and hold
semantics match benchmark.run_pair; only the per-side environment differs.
"""
import argparse
import hashlib
import json
import os
import pathlib
import selectors
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'bench/protocol'))
from benchmark import ROOT as BENCH_ROOT, revision, build_info  # noqa: E402


def ready(process, timeout):
    selector = selectors.DefaultSelector()
    selector.register(process.stdout, selectors.EVENT_READ)
    lines = []
    deadline = time.monotonic() + timeout
    try:
        while time.monotonic() < deadline:
            if not selector.select(max(0, deadline - time.monotonic())):
                break
            line = process.stdout.readline()
            if not line:
                break
            lines.append(line)
            try:
                if json.loads(line).get('ready'):
                    return ''.join(lines)
            except (ValueError, AttributeError):
                pass
    finally:
        selector.close()
    raise RuntimeError('peer not ready: ' + ''.join(lines))


def result(text, role):
    rows = []
    for line in text.splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if row.get('role') == role and not row.get('ready'):
            rows.append(row)
    if len(rows) != 1:
        raise RuntimeError('missing result for ' + role + ': ' + text)
    return rows[0]


def run(program, domain, count, payload, reliable, tx_app, rx_app, cpus, logs, tag):
    def argv(side, cpu):
        return ['taskset', '-c', str(cpu), str(program), side, str(domain),
                str(count), str(payload), str(int(reliable)), '0', '30']
    spin = os.environ.get('DDSZ_BENCH_SPIN_US', '')
    rx_env = os.environ.copy()
    rx_env['DDSZ_BENCH_HOLD_PONG'] = '1'
    rx_env['DDSZ_BENCH_APP_POLL'] = str(int(rx_app))
    if spin:
        rx_env['DDSZ_BENCH_SPIN_US'] = spin
    tx_env = os.environ.copy()
    tx_env['DDSZ_BENCH_APP_POLL'] = str(int(tx_app))
    if spin:
        tx_env['DDSZ_BENCH_SPIN_US'] = spin
    receiver = subprocess.Popen(argv('pong', cpus[1]), cwd=BENCH_ROOT,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True, bufsize=1,
                                env=rx_env)
    tx_text = ''
    rx_text = ''
    key = f'{domain}-ping-tx{int(tx_app)}-rx{int(rx_app)}-{int(reliable)}-{tag}'
    try:
        rx_text = ready(receiver, 30)
        sender = subprocess.run(argv('ping', cpus[0]), cwd=BENCH_ROOT,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                text=True, timeout=90, env=tx_env)
        tx_text = sender.stdout
        tail, _ = receiver.communicate(input='', timeout=60)
        rx_text += tail
        if sender.returncode or receiver.returncode:
            raise RuntimeError('peer failed ' + key + '\n' + tx_text + '\n' + rx_text)
        a = result(tx_text, 'ping')
        b = result(rx_text, 'pong')
        if a.get('wrong', 0) or b.get('wrong', 0):
            raise RuntimeError('invalid payload')
        if a['count'] != count or b['received'] != count + 500:
            raise RuntimeError('invalid latency accounting')
        return {'tx_app': tx_app, 'rx_app': rx_app, 'reliable': reliable,
                'p50_ns': a['p50_ns'], 'p99_ns': a['p99_ns'],
                'sender': a, 'receiver': b, 'logs': key}
    finally:
        if receiver.poll() is None:
            receiver.terminate()
            try:
                tail, _ = receiver.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                receiver.kill()
                tail, _ = receiver.communicate()
            rx_text += tail
        (logs / (key + '-tx.log')).write_text(tx_text)
        (logs / (key + '-rx.log')).write_text(rx_text)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--program', type=pathlib.Path,
                        default=ROOT / 'zig-out/bin/ddsz-protocol-bench')
    parser.add_argument('--domain', type=int, default=87)
    parser.add_argument('--count', type=int, default=500)
    parser.add_argument('--payload', type=int, default=256)
    parser.add_argument('--repeats', type=int, default=5)
    parser.add_argument('--cpus', default='12,13')
    parser.add_argument('--output', type=pathlib.Path, required=True)
    args = parser.parse_args()
    cpus = tuple(map(int, args.cpus.split(',')))
    logs = args.output.with_suffix('.logs')
    logs.mkdir(parents=True, exist_ok=True)
    manifest = {
        'date': time.strftime('%Y-%m-%dT%H:%M:%S%z'),
        'revision': revision(ROOT),
        'build': build_info(args.program),
        'binary_sha256': hashlib.sha256(args.program.read_bytes()).hexdigest(),
        'cpus': cpus, 'count': args.count, 'payload': args.payload,
        'repeats': args.repeats, 'transport': 'UDPv4 loopback',
    }
    rows = []
    combos = [(False, False), (True, False), (False, True), (True, True)]
    try:
        for repeat in range(args.repeats):
            order = combos[repeat % 4:] + combos[:repeat % 4]
            for tx_app, rx_app in order:
                row = {'repeat': repeat}
                try:
                    row.update(run(args.program, args.domain, args.count,
                                   args.payload, True, tx_app, rx_app, cpus,
                                   logs, f'r{repeat}'))
                    row['passed'] = True
                except Exception as error:
                    row['passed'] = False
                    row['error'] = str(error)
                rows.append(row)
                args.output.write_text(json.dumps(
                    {'manifest': manifest, 'attempts': rows}, indent=2) + '\n')
                print(json.dumps({k: v for k, v in row.items()
                                  if k not in ('sender', 'receiver')}), flush=True)
    finally:
        args.output.write_text(json.dumps(
            {'manifest': manifest, 'attempts': rows}, indent=2) + '\n')
    if any(not row['passed'] for row in rows):
        raise RuntimeError('latency probe failed; see ' + str(args.output))


if __name__ == '__main__':
    main()
