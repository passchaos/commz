# KEEP_LAST depth 1 fragmented ping

KEEP_LAST depth 1 is the DDS default history configuration, and it was the one
remaining fragmented latency pathology: a 64 KiB reliable ping took about
**1106 us**, while the same run with KEEP_ALL took 90 us and a 32744-byte
KEEP_LAST run took 36 us. The problem only appears when a sample needs more
than one datagram.

## Mechanism

With depth 1, `waitForHistorySpace` must drop the previous sample before the
next write, and it may only do that once every matched reliable reader has
acknowledged it. The reader rate-limits positive ACKs to `ack_interval_ns`
(1 ms by default). An unfragmented reply can carry a deferred ACK on its next
DATA, but `sendUserFragments` never appended one, so a fragmented reply left
the acknowledgment to the 1 ms deadline. Each round trip then waited for that
deadline, in both directions.

Per-iteration timing of the ping thread (temporary bench instrumentation):

| | write_us | wait_us |
| --- | --- | --- |
| KEEP_ALL | 16 | 35-60 |
| KEEP_LAST depth 1 | 16 or ~1010 | ~1090 or 50 |

The packet trace shows the same shape: one `ack defer`, then `due ack send`
about 1 ms later.

## What was tried and rejected

Deferring every rate-limited positive ACK and piggybacking it on the final
fragment fixed KEEP_LAST (61-65 us) but regressed KEEP_ALL from 50 to 65 us.
The cause was not the ACK work itself (`collectAck` measures 3-5 us) but the
fallback deadline: re-arming `pending_ack_ns` on every received sample set the
application poll's `control_dirty` flag and woke the reactor through the event
fd on every sample. Removing the per-sample deadline scheduling restored
KEEP_ALL to 47-51 us while keeping the piggyback, so the final design keeps
the deadline but stops re-arming it.

## The change

- `sendUserFragments` accepts `allow_piggyback` and appends a deferred
  ACKNACK to the final fragment datagram, mirroring `sendUserData`. The
  append is skipped when the datagram budget cannot hold it.
- A rate-limited positive ACK is deferred to the next DATA when the
  participant wrote a user sample within `ACK_PIGGYBACK_WINDOW_NS` (5 ms).
  A pure subscriber never defers and keeps the old rate-limited behavior.
- The fallback deadline is armed once. `appendPiggybackAckNack` keeps
  `pending_ack_ns`, and `sendDueAcks` compares the deadline with
  `last_ack_ns`: when a piggybacked ACK already covered it, the deadline is
  pushed forward instead of sending a duplicate.

## Results

Three runs per engine, 3000 samples of 65536 bytes, reliable ping,
keep_last_probe.py, full data in keep-last-ping.json:

| History | Engine | p50 | p99 | Peak RSS |
| --- | --- | --- | --- | --- |
| KEEP_ALL | ddsz | 46.0 / 45.5 / 45.9 us | 103-120 us | 3.5-3.8 MB |
| KEEP_ALL | FastDDS 3.6.2 | 78.0 / 78.5 / 78.3 us | 2074-2393 us | 3043.7 MB |
| KEEP_ALL | CycloneDDS 0.10.5 | 52.5 / 53.9 / 55.6 us | 3944-7721 us | 9.2-9.3 MB |
| KEEP_LAST 1 | ddsz | 45.6 / 45.3 / 45.4 us | 115-124 us | 3.4-3.5 MB |
| KEEP_LAST 1 | FastDDS 3.6.2 | 89.4 / 85.6 / 86.0 us | 2688-3176 us | 1506.4 MB |
| KEEP_LAST 1 | CycloneDDS 0.10.5 | 53.3 / 52.5 / 51.9 us | 228-1283 us | 8.7 MB |

ddsz leads both history modes: about 13% ahead of CycloneDDS for KEEP_ALL and
KEEP_LAST depth 1, and 41-47% ahead of FastDDS. The p99 is 20-50x lower than
either reference. The 32744-byte KEEP_LAST case, which already fit one
datagram, is unchanged at 36.4-36.6 us.

The fragmented 64 KiB path also uses scatter/gather since scatter-send.md,
which is why both ddsz rows dropped by about 4-5 us from the ACK-only
measurement.

## Verification

- `zig build test` passes 517 unit tests with 2 skipped, including a new
  duplex test that asserts a rate-limited positive ACK defers, is consumed by
  the response DATA, and reaches the peer without the deadline.
- `zig build test-all -j1` passes 730/732 with 2 skipped.
- `zig build test-loss -Doptimize=ReleaseFast` and the recovery suites pass.
- 64 KiB KEEP_LAST depth 1 under loss: reliable ping with `drop_every_n`
  10/20/50 completes with `wrong: 0`; reliable pub/sub of 500 samples with
  `drop_every_n` 10 and 20 delivers `lost: 0`, `duplicates: 0`.

## Reproduce

    zig build protocol-bench -Doptimize=ReleaseFast
    python3 -B bench/protocol/evidence/keep_last_probe.py
    DDSZ_BENCH_KEEP_LAST=1 taskset -c 13 ./zig-out/bin/ddsz-protocol-bench pong 200 3000 65536 1 0 30
    DDSZ_BENCH_KEEP_LAST=1 taskset -c 12 ./zig-out/bin/ddsz-protocol-bench ping 200 3000 65536 1 0 30
