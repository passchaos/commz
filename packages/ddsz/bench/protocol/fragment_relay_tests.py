"""Exercise the loss policy through real UDP sockets and opaque RTPS frames."""
import socket
import struct
import unittest
from unittest import mock

from fragment_relay import READY, READY_QUEUE_BYTES, FragmentRelay, sequence, submessages


HEADER = b'RTPS\x02\x03\x01\x0f' + bytes([0x43]) * 12


def packet(kind, body, endian='<'):
    return HEADER + bytes([kind, int(endian == '<')]) + struct.pack(endian + 'H', len(body)) + body


class RelayTests(unittest.TestCase):
    def test_ready_handoff_retains_64_large_samples_and_the_end_marker(self):
        relay = FragmentRelay(0, drops=0, fragment=2, wait_ready=True)
        pending = []
        # The standard 64-sample workload plus end marker exceeds 4 MiB,
        # even before adding RTPS headers. Deliver the marker after that burst.
        for sn in range(1, 66):
            for fragment, size in ((1, 31000), (2, 31000), (3, 3536)):
                body = struct.pack('<HH', 0, 28) + bytes(4) + b'\x00\x00\x01\x03'
                body += struct.pack('<iIIHHI', 0, sn, fragment, 1, 31000, 65536) + bytes(size)
                pending.append((packet(0x16, body), relay.writer))
        expected = list(pending)
        pending.append((READY, relay.reader))

        def receive(_):
            item = pending.pop(0)
            if item[0] == READY:
                relay.stop.set()
            return item

        try:
            with mock.patch.object(relay, 'socket') as incoming, \
                    mock.patch.object(relay, 'forward') as forward:
                incoming.recvfrom.side_effect = receive
                relay.run()
                self.assertIsNone(relay.error)
                self.assertGreater(relay.ready_received_ns, 0)
                self.assertEqual([(call.args[0], call.args[1]) for call in forward.call_args_list], expected)
                self.assertTrue(all(call.args[2] <= relay.ready_received_ns for call in forward.call_args_list))
                self.assertEqual(relay.pending_bytes, 0)
                self.assertEqual(relay.pending, [])
                report = relay.report()['ready_queue']
                self.assertGreater(report['peak_bytes'], 4 * 1024 * 1024)
                self.assertLessEqual(report['peak_bytes'], READY_QUEUE_BYTES)
                self.assertEqual(report['peak_packets'], len(expected))
        finally:
            relay.socket.close()

    def test_ready_handoff_remains_bounded_and_retains_overflow_evidence(self):
        relay = FragmentRelay(0, drops=0, fragment=2, wait_ready=True)
        data = packet(0x01, bytes(65000))
        count = READY_QUEUE_BYTES // len(data)
        try:
            with mock.patch.object(relay, 'socket') as incoming, \
                    mock.patch.object(relay, 'forward') as forward:
                incoming.recvfrom.side_effect = [(data, relay.writer)] * (count + 1)
                relay.run()
                self.assertEqual(relay.error, 'ready handoff queue limit exceeded')
                forward.assert_not_called()
            queue = relay.report()['ready_queue']
            self.assertEqual(queue['peak_bytes'], count * len(data))
            self.assertLessEqual(queue['peak_bytes'], READY_QUEUE_BYTES)
            self.assertEqual(len(queue['unforwarded']), count)
            self.assertEqual(queue['rejected']['bytes'], len(data))
        finally:
            relay.socket.close()

    def test_ready_handoff_queues_sdk_packets_until_reader_routes_feedback(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as reader, \
                socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as writer:
            for sock in (reader, writer):
                sock.bind(('127.0.0.1', 0))
                sock.settimeout(0.05)
            relay = FragmentRelay(0, drops=0, fragment=2, wait_ready=True)
            relay.reader, relay.writer = reader.getsockname(), writer.getsockname()
            destination = ('127.0.0.1', relay.port)
            data = packet(0x13, bytes(24))
            relay.thread.start()
            try:
                writer.sendto(data, destination)
                with self.assertRaises(socket.timeout):
                    reader.recvfrom(65535)
                reader.sendto(READY, destination)
                reader.settimeout(1)
                self.assertEqual(reader.recvfrom(65535)[0], data)
            finally:
                relay.finish()
            self.assertIsNone(relay.error)
            self.assertGreater(relay.ready_received_ns, 0)
            self.assertEqual(len(relay.events), 1)
            self.assertLess(relay.events[0]['received_ns'], relay.ready_received_ns)
            self.assertGreaterEqual(relay.events[0]['forwarded_ns'], relay.ready_received_ns)

    def test_repeated_fragment_loss_preserves_bytes_and_feedback(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as reader, \
                socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as writer:
            for sock in (reader, writer):
                sock.bind(('127.0.0.1', 0))
                sock.settimeout(1)
            relay = FragmentRelay(0, drops=2, fragment=2)
            relay.reader, relay.writer = reader.getsockname(), writer.getsockname()
            destination = ('127.0.0.1', relay.port)
            body = struct.pack('<HH', 0, 28) + bytes(4) + b'\x00\x00\x01\x03'
            body += struct.pack('<iIIHHI', 0, 1, 2, 1, 32, 96) + bytes(range(32))
            data = packet(0x16, body)
            relay.thread.start()
            try:
                for _ in range(3):
                    writer.sendto(data, destination)
                self.assertEqual(reader.recvfrom(65535)[0], data)
                # No earlier copy arrived: only the third transmission survived.
                reader.settimeout(0.03)
                with self.assertRaises(socket.timeout):
                    reader.recvfrom(65535)
                for count in (1, 2):
                    nack_body = b'\x00\x00\x01\x04\x00\x00\x01\x03'
                    nack_body += struct.pack('<iIIIII', 0, 1, 2, 1, 0x80000000, count)
                    nack = packet(0x12, nack_body)
                    reader.sendto(nack, destination)
                    self.assertEqual(writer.recvfrom(65535)[0], nack)
            finally:
                relay.finish()
            report = relay.report()
            self.assertIsNone(report['error'])
            self.assertEqual(report['stats']['writer_dropped'], 2)
            self.assertEqual(report['repaired_samples'], 1)
            self.assertEqual(report['serials'][0]['counts'], [1, 2])
            self.assertTrue(report['nack_counts_advance'])
            self.assertEqual([1, 2], [row['count'] for event in relay.events
                             for row in event['submessages'] if row['kind'] == 0x12])
            for event in relay.events:
                self.assertGreater(event['received_ns'], 0)
                if not event['dropped']:
                    self.assertGreaterEqual(event['forwarded_ns'], event['received_ns'])
            self.assertEqual([[2], [2]], [row['requested'] for event in relay.events
                             for row in event['submessages'] if row['kind'] == 0x12])

    def test_initial_sample_loss_drops_every_first_range_and_preserves_repairs(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as reader, \
                socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as writer:
            for sock in (reader, writer):
                sock.bind(('127.0.0.1', 0))
                sock.settimeout(0.05)
            relay = FragmentRelay(0, drops=0, fragment=2, drop_initial_sample=True)
            relay.reader, relay.writer = reader.getsockname(), writer.getsockname()
            destination = ('127.0.0.1', relay.port)
            packets = []
            for first in (1, 2, 3):
                body = struct.pack('<HH', 0, 28) + bytes(4) + b'\x00\x00\x01\x03'
                body += struct.pack('<iIIHHI', 0, 1, first, 1, 32, 96) + bytes(range(32))
                packets.append(packet(0x16, body))
            relay.thread.start()
            try:
                for data in packets:
                    writer.sendto(data, destination)
                with self.assertRaises(socket.timeout):
                    reader.recvfrom(65535)
                reader.settimeout(1)
                for data in packets:
                    writer.sendto(data, destination)
                    self.assertEqual(reader.recvfrom(65535)[0], data)
            finally:
                relay.finish()
            self.assertIsNone(relay.error)
            self.assertEqual(relay.stats['initial_sample_dropped'], 3)
            self.assertEqual(relay.stats['writer_forwarded'], 3)

    def test_big_endian_and_invalid_timestamp_do_not_hide_following_feedback(self):
        body = bytes(8) + struct.pack('>iIII', 1, 7, 4, 9)
        heartbeat = packet(0x13, body, '>')
        invalid_timestamp = b'\x09\x02\x00\x00'
        rows = list(submessages(HEADER + invalid_timestamp + heartbeat[20:]))
        self.assertEqual([row[0] for row in rows], [9, 0x13])
        self.assertEqual(sequence(rows[1][2], 8, rows[1][1]), (1 << 32) + 7)

    def test_lost_whole_sample_requests_preserve_the_next_feedback_datagram(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as reader, \
                socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as writer:
            for sock in (reader, writer):
                sock.bind(('127.0.0.1', 0))
                sock.settimeout(0.05)
            relay = FragmentRelay(0, drops=0, fragment=2, drop_whole_requests=2)
            relay.reader, relay.writer = reader.getsockname(), writer.getsockname()
            destination = ('127.0.0.1', relay.port)
            relay.thread.start()
            try:
                for count in (1, 2, 3):
                    body = b'\x00\x00\x01\x04\x00\x00\x01\x03'
                    body += struct.pack('<iIIII', 0, 1, 1, 0x80000000, count)
                    data = packet(0x06, body)
                    reader.sendto(data, destination)
                    if count < 3:
                        with self.assertRaises(socket.timeout):
                            writer.recvfrom(65535)
                    else:
                        self.assertEqual(writer.recvfrom(65535)[0], data)
            finally:
                relay.finish()
            self.assertIsNone(relay.error)
            self.assertEqual(relay.stats['whole_requests_dropped'], 2)
            self.assertEqual(relay.stats['feedback_forwarded'], 1)

    def test_truncated_datagram_is_an_explicit_failure(self):
        data = packet(0x13, bytes(24))
        with self.assertRaises(ValueError):
            list(submessages(data[:-1]))


if __name__ == '__main__':
    unittest.main()
