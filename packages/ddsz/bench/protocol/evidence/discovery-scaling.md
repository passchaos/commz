# Endpoint discovery scaling

`ddsz-bench scale <domain> <endpoints>` creates N writers on participant A and
N readers on participant B, all on distinct topics, and drives both
participants until every endpoint has a match. It measures endpoint creation
and match convergence separately.

## Before

1000 topics on each side took **12.9 s** to match (500 topics: 639 ms,
100 topics: 10 ms). `perf` attributed:

- 42% to `rebuildDeliveryCacheLocked` called from `handleSedpData`;
- 24% to `matchLocalReaderLocked`;
- 23% to topic/type name comparisons (`mem.eqlBytes`) under that scan.

Two independent O(N^3) paths were responsible:

1. Every SEDP sample rebuilt the whole delivery cache, which scans every
   remote endpoint and every local reader. The cache is only consumed on the
   data path, which already checks `delivery_cache_dirty`.
2. Every SEDP sample re-ran every local writer and reader, and each match
   function scans every remote endpoint. Only local endpoints on the arriving
   topic can change state.

## Change

- `handleSedpData` only revisits local writers/readers whose topic equals the
  arriving endpoint's topic, and sets `delivery_cache_dirty` instead of
  rebuilding the cache eagerly.
- The data path (`deliverUserPayload`, `sendPendingAck`) rebuilds the cache
  lazily once when it observes the dirty flag.

## After

Same host, same benchmark (`./zig-out/bin/ddsz-bench scale 170 N`). `deliver`
writes one sample per topic after matching, exercising the lazy delivery-cache
rebuild:

| Endpoints (each side) | create | match before | match after | delivered | deliver |
| --- | --- | --- | --- | --- | --- |
| 100 | 1.1 ms | 10.1 ms | 3.4-3.8 ms | 100 | 1.3 ms |
| 500 | 4.8-5.1 ms | 638.8 ms | 23.4-24.3 ms | 500 | 2.9 ms |
| 1000 | 10.1-10.6 ms | 12,880 ms | 39.3-41.9 ms | 1000 | 7.3-7.9 ms |
| 3000 | 29.2-30.1 ms | - | 168.1-173.9 ms | 3000 | 43.9-45.6 ms |
| 5000 | 48.6-51.5 ms | - | 430.1-435.6 ms | 5000 | 146.9-149.0 ms |
| 10000 | 101.6-103.1 ms | - | 1554.5-1563.4 ms | 10000 | 803.6-831.4 ms |

RSS is about 41 MB at 1000 topics, 94 MB at 3000, 167 MB at 5000 and 330 MB at
10000. The 1000-topic match is 194x faster and the curve stays near-linear.

## Late joiners and the SEDP history limit

`ddsz-bench scale-late <domain> <endpoints> <topic>` creates a third
participant after the first two have matched, with one reader on an existing
topic, and measures match and data delivery.

At 1500 topics the original `SEDP_HISTORY_LIMIT` of 1024 caused the initial
participants to match only 1024 endpoints: the SEDP writer evicted
unacknowledged samples during the creation burst, and the late joiner could
not resolve an evicted writer. The limit became `Config.sedp_history_limit`
and history trimming now respects the peer acknowledgement watermark, so a
creation burst larger than the limit still matches every endpoint. The default
is 16384; `DDSZ_BENCH_SEDP_HISTORY` overrides it in the benchmark.

| Endpoints | match | delivered | late match | late delivered |
| --- | --- | --- | --- | --- |
| 1000 | 39.3 ms | 1000 | 33.9 ms | yes |
| 3000 | 168.1 ms | 3000 | 78.9 ms | yes |
| 5000 | 435.6 ms | 5000 | 148.8 ms | yes |
| 10000 | 1561.7 ms | 10000 | 201.0 ms | yes |

The late reader is matched on the writer side before the sample is written, so
the measurement covers asymmetric SEDP completion as well as data delivery.

SEDP also keeps a 1 s keepalive heartbeat after every currently-known peer has
acknowledged the last sequence. Previously heartbeats stopped as soon as any
peer acknowledged, so a reader that missed the sample (or a late participant
whose reader was announced before the peer was discovered) was never prompted
to request it. The keepalive makes the writer's history reachable without
relying on the next endpoint announcement.

## 10000 topics: SEDP replay storm and ACK fan-out

At 10000 topics the late joiner previously matched the writer in 6.5 s but the
writer never learned the late reader (`late_endpoint=false`,
`late_writer_matched=false`). Per-peer counters showed the asymmetry: every
packet from the late participant to the first participant was dropped, while
the opposite direction delivered all 60000 samples.

Root cause: every 1 s SPDP reply replayed the sender's entire SEDP history.
With 10000 endpoints that is a 10000-datagram burst per peer per second. Each
received announcement sent its own ACKNACK, and each ACKNACK scanned the whole
SEDP history linearly for up to 256 requested samples. The resulting ACK storm
kept the receiver's socket queue saturated for seconds at a time, so the late
participant's sparse heartbeats, ACKNACKs and endpoint announcement were
dropped. It also made the initial match take 7 s and data delivery another
7 s.

Changes:

- Periodic SPDP replies send SEDP heartbeats only; the full history is sent
  once, when the peer is first discovered. Heartbeats let the peer request
  exactly what it missed.
- Positive SEDP ACKNACKs are coalesced to one per 10 ms per peer writer; a gap
  is still reported immediately so repair starts early.
- SEDP retransmission lookup uses binary search over the ordered history
  instead of a linear scan per requested bit.
- Remote endpoints are indexed by topic and local writers/readers are indexed
  by topic, so an announcement only visits endpoints that can match it.
- History replay to newly matched readers is skipped when the participant has
  no durable writers, and only runs when the arriving endpoint is a reader.
- SEDP history trimming stops at the lowest per-peer acknowledgement watermark,
  so a 10000-endpoint creation burst is not cut off by the history limit. The
  default limit is 16384 and a 4x hard cap bounds memory for silent peers.

Result at 10000 topics (same host, `ddsz-bench scale-late 170 10000 0`):
match 6955 ms -> 1554 ms, delivery 7017 ms -> 804 ms, late match 6519 ms ->
201 ms, and `late_endpoint`/`late_writer_matched`/`late_delivered` are all
true. The two-participant baseline uses 330 MB; the late joiner adds its own
20000 endpoint records, each with an 8 KiB reliable receive window. (The
memory accounting below supersedes that last sentence.)

## Lazy reliable receive windows

The 8 KiB `ReliableRxState` used to be embedded in every discovered endpoint
record, including remote readers that never receive data and best-effort
writers that cannot repair loss. At 10000 topics the endpoint hash map then
held 16384 slots of about 8.8 KiB per participant; growth copied the whole map
and the late joiner added another 160 MB.

`EndpointRecord.rx` is now a pointer allocated on the first DATA, HEARTBEAT,
HEARTBEAT_FRAG or GAP for a remote writer (`ensureRx`), and SEDP refresh moves
the pointer instead of copying the window twice per re-announcement.

Measured with alternating baseline (`9b4aa79` worktree) and changed binaries,
same ReleaseFast build settings, host load average 14 on 12 CPUs from an
unrelated build:

| Endpoints | Before RSS | After RSS | Before match | After match |
| --- | --- | --- | --- | --- |
| 1000 | 39.8 MB | 16.7 MB | 40.0 ms | 25.5 ms |
| 5000 | 166.9 MB | 68.4 MB | 484.1 ms | 403.0 ms |
| 10000 | 330.1 MB | 133.6 MB | 1769.4 ms | 1592.9 ms |

Late joiners (`scale-late`, third participant): 1000 37.6 -> 18.4 ms,
5000 186.9 -> 78.2 ms, 10000 220.6 -> 114.3 ms; RSS 68.9 -> 22.1 MB,
291.5 -> 89.1 MB, 444.0 -> 154.4 MB. Delivery time and reliable/best-effort
throughput are unchanged within noise (10000-topic delivery 963 -> 918 ms;
`throughput-reliable` 3.40M -> 3.49M samples/s; best-effort 6.65M -> 6.83M
samples/s).

`zig build test` adds two endpoint-record tests for on-demand allocation and
the best-effort path; the full suite is 538 unit (2 skipped) and 229
integration tests.

## Batched SEDP replay

History replay issued one datagram and one `sendto` per announcement, so a
10000-endpoint replay cost 10000 datagrams. Plain SEDP samples now share one
RTPS header and INFO_DST/INFO_TS prefix up to 8 KiB per datagram
(`SEDP_BATCH_BYTES`); secure SEDP keeps its per-sample protected path. A
10000-endpoint replay becomes roughly 500 datagrams.

Alternating the previous commit (`ab597fe`) and this change on the same host:

| Endpoints | Previous match | Batched match |
| --- | --- | --- |
| 1000 | 19.5, 19.7 ms | 15.4, 14.2 ms |
| 5000 | 341.4, 343.3 ms | 306.0, 311.7 ms |
| 10000 | 1359.0, 1439.6, 1367.5 ms | 1321.3, 1290.1, 1295.2 ms |

Delivery and RSS are unchanged. The batching unit test captures the replay
socket and asserts one datagram carries all three DATA submessages. CycloneDDS
0.10.5 (`run_cyclone_large_interop.sh`) and FastDDS 2.6.11
(`run_fastdds_interop.sh` with reliable QoS) accept the batched datagrams in
both directions.

## Verification

- `zig build test`: 539/541 pass (2 skipped), including "receive window is
  allocated on first use and reused", "best-effort endpoint keeps the
  receive window unallocated" and "SEDP history replay batches multiple DATA
  submessages per datagram".
- `zig build test-integration`: 229/229 pass, including "late reader matches
  across a many-topic domain" and "SEDP history retains unacknowledged
  announcements beyond the limit".
- CycloneDDS 0.10.5 large reliable interop and FastDDS 2.6.11 reliable interop
  pass in both directions after the change.

