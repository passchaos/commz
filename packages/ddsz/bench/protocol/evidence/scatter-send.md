# Scatter/gather fragmented send

After the ACK piggyback change the 64 KiB reliable ping was 50.3-51.0 us, and
the reliable-versus-best-effort delta was +7.6 us. The remaining cost was the
send path itself: `sendUserFragments` built each DATA_FRAG datagram by
appending the 31 KB fragment to `tx_buf`, copying a payload that already lived
in a stable buffer for the duration of the send.

## Change

- `wire.Builder.addDataFragHeader` writes the DATA_FRAG submessage header,
  fixed body and inline QoS, and patches the submessage length and padding as
  if the payload were present. The caller sends the payload separately.
- `transport.Socket.sendToVec` sends an iovec array with `sendmsg`, keeping
  the same EAGAIN/ENOBUFS retry behavior as `sendTo`.
- `sendUserFragments` builds `[header][fragment][padding][ack?]` and sends it
  with one `sendmsg`. The deferred ACKNACK must follow the payload, so it is
  built into a per-writer scratch buffer (`piggyback_buf`) instead of being
  appended to the header buffer.
- Only unprotected UDP scatters. Participants with RTPS protection
  (`rtps_key != null`), per-reader protection, or a TCP destination keep the
  copied path, so whole-message protection and stream framing are unchanged.

## Tests

- `wire.zig`: for 1-10 byte payloads, with and without inline QoS,
  header + payload + padding is byte-identical to `addDataFrag`.
- `socket.zig`: a three-iovec loopback send delivers the concatenation.

## Results

64 KiB reliable ping, 3000 samples, three runs per engine:

| Metric | Before | After |
| --- | --- | --- |
| ddsz reliable p50 | 50.3-51.0 us | 45.1-46.4 us |
| ddsz best-effort p50 | 42.8-43.1 us | 42.0-43.1 us |
| reliable-versus-best-effort delta | +7.6 us | +2.4-3.5 us |

Cross-engine after the change (keep-last-ping.json, history-chunks.json):

| Engine | KEEP_ALL p50 | KEEP_LAST 1 p50 |
| --- | --- | --- |
| ddsz | 45.5-46.4 us | 45.3-45.6 us |
| CycloneDDS 0.10.5 | 52.7-54.4 us | 51.9-53.3 us |
| FastDDS 3.6.2 | 78.4-78.7 us | 85.6-89.4 us |

The remaining reliable overhead at 64 KiB is 2-4 us, essentially the history
copy. The 32744-byte benchmark payload still fits one DATA after the 24-byte
frame header is added? It does not: the frame makes the sample 32768 bytes, so
it is fragmented (31000 + 1768) and already uses the scatter path. Its
36.1-36.4 us is unchanged by this work.

A follow-up tried routing one-payload batches through the single-DATA path
with the same scatter treatment. It was reverted: the 32744-byte case is
fragmented anyway, and the 1024-byte reliable ping rose from 8.6-8.9 to
9.75 us because the delegation added the piggybacked-ACK processing without a
meaningful copy to remove. The fragment path is where the copy mattered.

## Verification

- `zig build test` passes 517 unit tests with 2 skipped.
- `zig build test-all -j1` passes 730/732 with 2 skipped.
- `zig build test-loss -Doptimize=ReleaseFast`, `test-recovery`,
  `test-sample-recovery`, `test-fragment-recovery` and
  `test-fragment-repair` pass.
- The 64 KiB loss runs (KEEP_ALL and KEEP_LAST depth 1) still deliver every
  sample; the fragment paths are also covered by the fragment repair suites.

## Reproduce

    zig build protocol-bench -Doptimize=ReleaseFast
    taskset -c 13 ./zig-out/bin/ddsz-protocol-bench pong 200 3000 65536 1 0 30
    taskset -c 12 ./zig-out/bin/ddsz-protocol-bench ping 200 3000 65536 1 0 30
    python3 -B bench/protocol/evidence/history_chunks_probe.py
