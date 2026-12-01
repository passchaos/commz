#!/usr/bin/env python3
"""Verify SDK-to-ddsz fragment recovery with repeated independent UDP loss."""
import argparse
import collections
import gzip
import hashlib
import json
import os
import pathlib
import platform
import socket
import struct
import threading
import time

from benchmark import ROOT, build_info, revision, run_pair, shared_libraries
from compare_ddsz import fingerprints

READY = b'DDSZ_RELAY_READY_V1'
READY_QUEUE_BYTES = 8 * 1024 * 1024
READY_QUEUE_PACKETS = 4096


def submessages(packet):
    """Parse only wire headers; forwarded datagrams are never rewritten."""
    if len(packet) < 20 or packet[:4] != b'RTPS':
        raise ValueError('invalid RTPS datagram')
    offset = 20
    while offset < len(packet):
        if offset + 4 > len(packet):
            raise ValueError('truncated RTPS submessage header')
        kind, flags = packet[offset:offset + 2]
        endian = '<' if flags & 1 else '>'
        size, = struct.unpack_from(endian + 'H', packet, offset + 2)
        end = offset + 4 + size
        if size == 0 and kind not in (1, 9):
            end = len(packet)
        if end > len(packet):
            raise ValueError('truncated RTPS submessage body')
        yield kind, endian, packet[offset + 4:end]
        offset = end


def sequence(body, offset, endian):
    high, low = struct.unpack_from(endian + 'iI', body, offset)
    return (high << 32) + low


class FragmentRelay:
    """One loopback socket, fixed standard peer ports, bounded packet log."""
    def __init__(self, domain, drops, fragment, drop_initial_sample=False, drop_whole_requests=0, wait_ready=False):
        base = 7400 + domain * 250
        self.reader = ('127.0.0.1', base + 13)  # participant 1
        self.writer = ('127.0.0.1', base + 11)  # SDK participant 0
        self.drops, self.fragment = drops, fragment
        self.drop_initial_sample = drop_initial_sample
        self.initial_seen = set()
        self.drop_whole_requests = drop_whole_requests
        self.whole_requests_seen = 0
        self.wait_ready = wait_ready
        self.ready = not wait_ready
        self.ready_received_ns = 0
        self.pending = []
        self.pending_bytes = 0
        self.peak_pending_bytes = 0
        self.peak_pending_packets = 0
        self.rejected_pending = None
        self.socket = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4 * 1024 * 1024)
        self.socket.bind(('127.0.0.1', 0))
        self.socket.settimeout(0.1)
        self.port = self.socket.getsockname()[1]
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.error = None
        self.events = []
        self.seen = collections.Counter()
        self.forwarded = collections.Counter()
        self.stats = collections.Counter()

    def run(self):
        try:
            while not self.stop.is_set():
                try:
                    packet, source = self.socket.recvfrom(65535)
                    received_ns = time.monotonic_ns()
                except socket.timeout:
                    continue
                if packet == READY and source == self.reader:
                    self.ready_received_ns = received_ns
                    self.ready = True
                    for saved_packet, saved_source, saved_ns in self.pending:
                        self.forward(saved_packet, saved_source, saved_ns)
                    self.pending.clear()
                    self.pending_bytes = 0
                    continue
                if not self.ready and source != self.reader:
                    if self.pending_bytes + len(packet) > READY_QUEUE_BYTES or len(self.pending) >= READY_QUEUE_PACKETS:
                        self.rejected_pending = self.pending_record(packet, source, received_ns)
                        raise RuntimeError('ready handoff queue limit exceeded')
                    self.pending.append((packet, source, received_ns))
                    self.pending_bytes += len(packet)
                    self.peak_pending_bytes = max(self.peak_pending_bytes, self.pending_bytes)
                    self.peak_pending_packets = max(self.peak_pending_packets, len(self.pending))
                    continue
                self.forward(packet, source, received_ns)
        except Exception as error:
            self.error = str(error)

    @staticmethod
    def pending_record(packet, source, received_ns):
        return {'received_ns': received_ns, 'source_port': source[1],
                'bytes': len(packet), 'sha256': hashlib.sha256(packet).hexdigest()}

    def forward(self, packet, source, received_ns):
        if len(self.events) >= 100000:
            raise RuntimeError('relay packet log limit exceeded')
        from_reader = source == self.reader
        event = {'direction': 'feedback' if from_reader else 'writer',
                 'received_ns': received_ns,
                 'guid_prefix': packet[8:20].hex(),
                 'source_port': source[1], 'bytes': len(packet),
                 'sha256': hashlib.sha256(packet).hexdigest(), 'submessages': []}
        drop = False
        initial_drop = False
        whole_request_drop = False
        targets = []
        for kind, endian, body in submessages(packet):
            row = {'kind': kind}
            if kind == 0x16:  # DATA_FRAG
                row.update(sn=sequence(body, 12, endian), reader=body[4:8].hex(), writer=body[8:12].hex())
                first, n, size, sample = struct.unpack_from(endian + 'IHHI', body, 20)
                row.update(first=first, fragments=n, fragment_size=size, sample_size=sample)
                if not from_reader and self.drop_initial_sample and row['sn'] == 1:
                    initial_key = (packet[8:20].hex() + row['writer'], first)
                    if initial_key not in self.initial_seen:
                        self.initial_seen.add(initial_key)
                        initial_drop = drop = True
                if not from_reader and first <= self.fragment < first + n:
                    key = (packet[8:20].hex() + row['writer'], row['sn'])
                    self.seen[key] += 1
                    targets.append(key)
                    if self.seen[key] <= self.drops:
                        drop = True
            elif kind == 0x13:  # HEARTBEAT_FRAG
                row.update(sn=sequence(body, 8, endian))
                row['last'], row['count'] = struct.unpack_from(endian + 'II', body, 16)
            elif kind == 0x07:  # HEARTBEAT
                row.update(reader=body[:4].hex(), writer=body[4:8].hex(),
                           first=sequence(body, 8, endian), last=sequence(body, 16, endian))
                row['count'], = struct.unpack_from(endian + 'I', body, 24)
            elif kind in (0x12, 0x06):  # NACK_FRAG, ACKNACK
                row.update(reader=body[:4].hex(), writer=body[4:8].hex())
                if kind == 0x12:
                    row.update(sn=sequence(body, 8, endian))
                    row['base'], bits = struct.unpack_from(endian + 'II', body, 16)
                    bitmap_offset = 24
                else:
                    row['base'] = sequence(body, 8, endian)
                    bits, = struct.unpack_from(endian + 'I', body, 16)
                    bitmap_offset = 20
                if bits > 256:
                    raise ValueError('feedback exceeds 256-bit wire limit')
                row['bits'] = bits
                words = (bits + 31) // 32
                bitmap = struct.unpack_from(endian + 'I' * words, body, bitmap_offset)
                row['requested'] = [row['base'] + bit for bit in range(bits)
                                    if bitmap[bit // 32] & (1 << (31 - bit % 32))]
                if from_reader and kind == 0x06 and 1 in row['requested']:
                    self.whole_requests_seen += 1
                    if self.whole_requests_seen <= self.drop_whole_requests:
                        whole_request_drop = drop = True
                row['count'], = struct.unpack_from(endian + 'I', body, bitmap_offset + words * 4)
            event['submessages'].append(row)
        event['dropped'] = drop
        event['initial_sample_drop'] = initial_drop
        event['whole_request_drop'] = whole_request_drop
        self.events.append(event)
        self.stats[event['direction'] + ('_dropped' if drop else '_forwarded')] += 1
        if initial_drop:
            self.stats['initial_sample_dropped'] += 1
        if whole_request_drop:
            self.stats['whole_requests_dropped'] += 1
        if not drop:
            self.socket.sendto(packet, self.writer if from_reader else self.reader)
            event['forwarded_ns'] = time.monotonic_ns()
            self.forwarded.update(targets)

    def finish(self):
        self.stop.set()
        self.thread.join(timeout=2)
        self.socket.close()
        if self.thread.is_alive():
            raise RuntimeError('relay did not terminate')

    def report(self):
        nacks = [row for event in self.events if event['direction'] == 'feedback'
                 for row in event['submessages'] if row['kind'] == 0x12]
        heartbeats = sum(row['kind'] == 0x13 for event in self.events
                         for row in event['submessages'])
        serials = collections.defaultdict(list)
        for row in nacks:
            serials[(row['reader'], row['writer'])].append(row['count'])
        advances = all(0 < ((b - a) & 0xffffffff) < 0x80000000
                       for counts in serials.values() for a, b in zip(counts, counts[1:]))
        repaired = sum(self.seen[key] > self.drops and self.forwarded[key] > 0 for key in self.seen)
        return {'stats': dict(self.stats), 'ready_received_ns': self.ready_received_ns,
                'ready_queue': {'limit_bytes': READY_QUEUE_BYTES, 'limit_packets': READY_QUEUE_PACKETS,
                                'peak_bytes': self.peak_pending_bytes, 'peak_packets': self.peak_pending_packets,
                                'unforwarded': [self.pending_record(*packet) for packet in self.pending],
                                'rejected': self.rejected_pending},
                'targeted_samples': len(self.seen),
                'repaired_samples': repaired, 'heartbeat_frag_packets': heartbeats,
                'nack_frag_packets': len(nacks), 'nack_counts_advance': advances,
                'repeated_fragment_requests': sum(n > 1 for n in collections.Counter(
                    (row['reader'], row['writer'], row['sn']) for row in nacks).values()),
                'serials': [{'reader': key[0], 'writer': key[1], 'counts': counts}
                            for key, counts in serials.items()], 'error': self.error}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=pathlib.Path, default=ROOT)
    parser.add_argument('--build-dir', type=pathlib.Path, default=pathlib.Path('/tmp/ddsz-protocol-bench'))
    parser.add_argument('--peers', default='fastdds,cyclone')
    parser.add_argument('--count', type=int, default=16)
    parser.add_argument('--payload', type=int, default=65536)
    parser.add_argument('--drops', type=int, default=2)
    parser.add_argument('--fragment', type=int, default=2)
    parser.add_argument('--drop-initial-sample', action='store_true',
                        help='also drop each initial DATA_FRAG range of RTPS sequence one')
    parser.add_argument('--wait-ready', action='store_true', help='queue SDK user datagrams until the benchmark reader signals routing is ready')
    parser.add_argument('--drop-whole-requests', type=int, default=0,
                        help='drop the first N ACKNACK datagrams requesting sequence one')
    parser.add_argument('--repeats', type=int, default=3)
    parser.add_argument('--domain', type=int, default=90)
    parser.add_argument('--cpus', default='12,13')
    parser.add_argument('--output', type=pathlib.Path, required=True)
    args = parser.parse_args()
    cpus = tuple(map(int, args.cpus.split(',')))
    peers = args.peers.split(',')
    if len(cpus) != 2 or len(set(cpus)) != 2 or not set(cpus) <= os.sched_getaffinity(0):
        raise ValueError('two distinct available CPUs required')
    if not set(peers) <= {'fastdds', 'cyclone'} or min(args.count, args.repeats, args.fragment) < 1:
        raise ValueError('valid SDK peers and positive counts required')
    if min(args.drops, args.drop_whole_requests) < 0 or not 0 <= args.domain <= 232:
        raise ValueError('nonnegative drops and valid UDP domain required')
    root = args.root.resolve()
    programs = {'ddsz': root / 'zig-out/bin/ddsz-protocol-bench'}
    programs.update({peer: args.build_dir / (peer + '-protocol') for peer in ('fastdds', 'cyclone')})
    mode = build_info(programs['ddsz'])
    if mode['library_mode'] != 'ReleaseFast' or mode['adapter_mode'] != 'ReleaseFast':
        raise RuntimeError('ReleaseFast library and adapter required')
    manifest = {'date': time.strftime('%Y-%m-%dT%H:%M:%S%z'), 'cpus': cpus,
                'uname': platform.uname()._asdict(), 'revision': revision(root), 'build': mode,
                'source_sha256': fingerprints(root),
                'relay_source_sha256': hashlib.sha256(pathlib.Path(__file__).read_bytes()).hexdigest(),
                'workload': {'count': args.count, 'payload': args.payload, 'drops': args.drops,
                             'fragment': args.fragment, 'repeats': args.repeats, 'peers': peers,
                             'drop_initial_sample': args.drop_initial_sample,
                             'drop_whole_requests': args.drop_whole_requests, 'wait_ready': args.wait_ready},
                'binary_sha256': {key: hashlib.sha256(p.read_bytes()).hexdigest() for key, p in programs.items()},
                'shared_library_sha256': shared_libraries(programs),
                'transport': 'UDPv4 loopback; shared memory and data sharing disabled',
                'loss': f'drop first {args.drops} datagrams containing fragment {args.fragment} per sample, including end marker'
                        + ('; also drop every first DATA_FRAG range of sequence one' if args.drop_initial_sample else ''),
                'feedback_loss': f'drop first {args.drop_whole_requests} ACKNACK datagrams requesting sequence one',
                'purpose': 'full reliable delivery and real fragment feedback correctness; no performance claim'}
    rows = []
    args.output.parent.mkdir(parents=True, exist_ok=True)
    logs = args.output.with_suffix('.logs')
    logs.mkdir(exist_ok=True)

    def save():
        args.output.write_text(json.dumps({'manifest': manifest, 'attempts': rows}, indent=2) + '\n')

    try:
        for repeat in range(args.repeats):
            for peer in peers if repeat % 2 == 0 else list(reversed(peers)):
                domain = args.domain + len(rows) % (233 - args.domain)
                relay = FragmentRelay(domain, args.drops, args.fragment, args.drop_initial_sample, args.drop_whole_requests, args.wait_ready)
                relay.thread.start()
                row = {'tx': peer, 'rx': 'ddsz', 'repeat': repeat, 'domain': domain,
                       'payload': args.payload, 'count': args.count, 'passed': False}
                try:
                    row.update(run_pair(programs, peer, 'ddsz', 'pub', domain, args.count,
                                        args.payload, True, False, cpus, logs,
                                        tag=f'relay-r{repeat}', rx_extra=('0', '0', str(relay.port))))
                    row['passed'] = True
                except Exception as error:
                    row['error'] = str(error)
                finally:
                    relay.finish()
                    report = relay.report()
                    row['relay'] = report
                    wire_log = f'{domain}-{peer}-relay-r{repeat}.json.gz'
                    (logs / wire_log).write_bytes(gzip.compress(
                        (json.dumps(relay.events, indent=2) + '\n').encode(), mtime=0))
                    row['wire_log'] = wire_log
                    if report['error'] or report['targeted_samples'] != args.count + 1 or report['repaired_samples'] != args.count + 1:
                        row['passed'] = False
                        row['relay_validation_error'] = 'relay failed or every sample including end marker was not targeted and repaired'
                    if not report['nack_counts_advance']:
                        row['passed'] = False
                        row['relay_validation_error'] = 'real NACK_FRAG transmission counts did not advance'
                    if args.drops > 0 and report['repeated_fragment_requests'] == 0:
                        row['passed'] = False
                        row['relay_validation_error'] = 'repeated real NACK_FRAG requests were not observed'
                    if args.wait_ready and report['ready_received_ns'] == 0:
                        row['passed'] = False
                        row['relay_validation_error'] = 'reader routing ready handoff was not observed'
                    if report['stats'].get('whole_requests_dropped', 0) != args.drop_whole_requests:
                        row['passed'] = False
                        row['relay_validation_error'] = 'requested whole-sample feedback loss was not exercised'
                    # Timing is retained in the SDK result, but this relay is
                    # a correctness experiment and never assigns a perf metric.
                    row.pop('delivered_per_second', None)
                    rows.append(row)
                    save()
                    print(json.dumps(row), flush=True)
    finally:
        save()
    if any(not row['passed'] for row in rows):
        raise RuntimeError('receiver recovery failed; see ' + str(args.output))


if __name__ == '__main__':
    main()
