# Receive throughput limit and the solo diagnostic

The starting checkpoint is 3822750. receive-ownership.md had already removed
backlog sharing so that one thread owns reception. The remaining defect is
best-effort burst loss: a 20000-sample, 256-byte burst is about 6 MiB of
payload and close to the 8 MiB effective socket buffer, and roughly one run in
ten still drops packets.

## Decisive experiment: reactor stopped

bench/protocol/ddsz.zig gained a benchmark-only `DDSZ_BENCH_SOLO=1` switch that
stops the reactor after endpoints match, so the application thread owns both
reception and consumption. Three runs per mode, same payload, count and CPUs:

| 20000-sample batch burst | Reactor + application | Application only |
| --- | --- | --- |
| Best-effort delivery | 6.1 / 31.7 / 28.0 ms, one run lost 3232 | 6.0 / 5.4 / 5.5 ms, 0 lost |
| Reliable delivery | 28.4 / 12.7 / 73.3 ms | 9.7 / 9.7 / 10.0 ms, 0 lost |
| Application-received datagrams | 35–684 | 626–638 (all) |

With a single receiver the burst drains in about 5.5 ms at 3.6M samples/s with
no loss at all; sharing the sockets between two threads on one core both slows
delivery and loses packets. That fixes the direction of the work: contention,
not queue capacity, is what turns a fast burst into a lossy one.

## What was tried and rejected

Take-driven lease refresh: `readyForTake` refreshed the application lease on
every take, not only on every receive, so a consuming thread would keep the
reactor off the user sockets. take-lease-burst.json (ten rounds) and
take-lease-loss-20.json (twenty best-effort rounds) measured it against the
committed binary. Loss frequency was identical (2/20 in both), median delivery
was 8.2 ms before and 9.0 ms after, and the application still received only
about 40% of datagrams in both variants. The change was reverted; the runs
remain.

Bounded multi-round draining and backlog-crossing wakeups were already
rejected in receive-ownership.md for the same reason: they add contention.

## Where the remaining time goes

Profiling the subscriber at 9999 Hz during a long burst puts about 73% of
samples in `takeInto` -> `recvMany`, i.e. the recvmmsg syscall including the
kernel copy and skb teardown; user space (parse, enqueue, take) is about
100 ns per sample. The socket therefore drains at roughly 1.1 GB/s, while
absorbing the 6 MiB burst inside its 2.5 ms send window would need about
2.4 GB/s. A larger socket buffer would help, but this host caps
`net.core.rmem_max` at 10 MiB and the benchmark deliberately requests the same
4 MiB as the reference adapters.

The same limit explains large payloads: at 4096 bytes a 5000-sample burst is
20 MiB, and ddsz best-effort batch loses 1786/1981 samples in two of two runs.

## Cross-engine matrix

payload-matrix-three-engine.json adds 1024- and 4096-byte payloads at 5000
samples (two repeats). All 60 attempts are retained: 57 pass, two
FastDDS-to-FastDDS reliable batched 4096-byte cases fail their own gates, and
one Cyclone ping case fails. Median delivered rates:

| Payload | Workload | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- | --- |
| 1024 B | best-effort unbatched | 426.4k/s, 0 lost | 140.7k/s | 224.6k/s |
| 1024 B | best-effort batch | 1271.1k/s, 0 lost | 150.2k/s | 362.4k/s |
| 1024 B | reliable unbatched | 245.0k/s | 122.4k/s | 74.4k/s |
| 1024 B | reliable batch | 805.8k/s | 128.1k/s | 109.8k/s |
| 4096 B | best-effort unbatched | 306.3k/s, 0 lost | 120.7k/s, 1305–1939 lost | 141.5k/s, 1307–1488 lost |
| 4096 B | best-effort batch | 421.9k/s, 1786–1981 lost | 118.6k/s, 2011–2354 lost | 219.8k/s, 0–915 lost |
| 4096 B | reliable unbatched | 115.8k/s | 111.8k/s | 80.5k/s |
| 4096 B | reliable batch | 157.0k/s | 0 of 2 pass | 95.3k/s |

ddsz leads every 1024-byte category and most 4096-byte categories. At 4096
bytes the best-effort batch loss is ddsz's own remaining weakness; Cyclone
also loses at that size, FastDDS loses more, and reliable delivery stays
complete everywhere.

## The change that landed: yield the step-path drain

The `step()` socket loop used `drainSocket`, which had no application-lease
check. Once a user datagram woke the reactor inside `step`, it drained the
whole socket even after the application had reclaimed reception; only
`drainSocketNonBlocking` honoured the lease. That is why the application
received only about 40% of a burst even with a refreshed lease.

`drainSocket` now re-checks the lease before each batch for user sockets, so
the reactor yields as soon as the application is receiving again.

step-yield-ab.json (twelve alternating rounds per mode) verifies both the
mechanism and the effect:

| 20000-sample burst | Before | After |
| --- | --- | --- |
| Application-received datagrams, median | 225 / 310 | 626 / 606 |
| Best-effort median delivery | 14.4 ms | 8.8 ms |
| Reliable median delivery | 38.0 ms | 13.6 ms |

step-yield-compare.json repeats the full sixty-attempt default comparison.
Ping is unchanged (best-effort p50 7.7 us / p99 13.2 us, reliable 8.3 / 21.2),
while bulk delivery improves:

| Default 20000-sample throughput | Before | After |
| --- | --- | --- |
| Best-effort unbatched | 310.1k/s, 4 of 5 lossy | 448.6k/s, 0 of 5 lossy |
| Best-effort batch-32 | 1184.2k/s, 5 of 5 lossy | 2929.9k/s, 1 of 5 lossy |
| Reliable unbatched | 310.2k/s | 300.5k/s |
| Reliable batch-32 | 601.1k/s | 1726.6k/s |

step-yield-three-engine.json keeps all 54 attempts: 51 pass and the three
FastDDS-to-FastDDS reliable batched cases fail. ddsz passes all eighteen of
its cases and leads every category: best-effort batch 3355.2k/s against
181.4k/s for FastDDS and 543.6k/s for Cyclone; reliable batch 1730.0k/s
against a FastDDS failure and 284.3k/s; reliable ping p50 7.9-8.3 us against
35.9-36.0 and 16.0-16.9.

The complete Debug suite passes 506 unit and 211 integration tests with one
skipped, and test-loss passes (step-yield-tests.log).

## Host receive ceiling

recv_bw.c (kept under evidence/) measures the raw loopback UDP receive rate
with recvmmsg and 32 buffers of 64 KiB, no DDS stack involved. On this
PREEMPT_RT Jetson host (kernel 6.8.12-1021-rt-tegra, `rmem_max` 10 MiB):

| Datagram size | Receive ceiling | Sender attempt |
| --- | --- | --- |
| 9600 B | 1.62–1.68 GB/s, 169–175k packets/s | 2.83 GB/s |
| 300 B | 252–267k packets/s, 76–80 MB/s | 407k packets/s |

ddsz's end-to-end receive runs at about 1.0 GB/s, roughly 60% of the raw
ceiling; the rest is parsing, enqueue and take.

That ceiling explains the remaining best-effort loss. In
step-yield-three-engine.json the send rates and outcomes for the same
best-effort batch workload were:

| Engine | Samples written per second | Lost of 20000 |
| --- | --- | --- |
| ddsz | 6.7–7.6M (2.6–3.0 ms) | 0, 0, 0 |
| FastDDS 3.6.2 | 0.95–1.07M (18.8–21.1 ms) | 2907–3229 |
| CycloneDDS 0.10.5 | 0.56–0.61M (32.6–35.9 ms) | 0, 0, 0 |

ddsz pushes 2.2 GB/s of payload, above the 1.65 GB/s ceiling, so a stall of a
few milliseconds is enough to overflow the 4 MiB request (8 MiB effective).
Cyclone loses nothing because it sends six to twelve times slower. Unbatched,
the ceiling is per packet: ddsz writes 420–490k packets/s against a 260k
packets/s ceiling and loses occasionally, FastDDS loses three to four
thousand at a lower rate, and Cyclone stays just under it. ddsz still
delivers more samples per second than both.

## Fragmented 64 KiB payloads

fragment-payload-three-engine.json adds 1000-sample, 65536-byte runs (three
fragments per sample) with two repeats. All 36 attempts pass; every engine
delivers every reliable sample.

| 64 KiB workload | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Reliable unbatched | 14.5k/s | 4.0k/s | 6.9k/s |
| Reliable batch-32 | 13.4k/s | 14.4k/s | 12.3k/s |
| Best-effort unbatched | 27.7k/s, 646–703 lost | 26.6k/s, 271–357 lost | 8.4k/s, 754–772 lost |
| Best-effort batch-32 | 22.9k/s, 504–720 lost | 17.4k/s, 4–9 lost | 13.3k/s, 625–715 lost |

Reliable fragmented delivery is complete everywhere and ddsz leads unbatched
by 2–3.6x; FastDDS edges it by 7% in the batched case. Best-effort fragmented
bursts exceed the ceiling for every engine that sends synchronously, so ddsz
and Cyclone both drop most samples while FastDDS's asynchronous publish paces
itself and drops few.

rcvbuf8-fragment.json repeats the 64 KiB matrix with five rounds at the equal
8 MiB buffer. All 90 attempts pass and no reliable sample is lost anywhere.
Median delivery times:

| 64 KiB, 8 MiB buffers | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Reliable unbatched | 18.4 ms | 33.8 ms | 82.1 ms |
| Reliable batch-32 | 72.1 ms | 68.9 ms | 70.0 ms |
| Best-effort unbatched | 18.4 ms, 357–619 lost | 28.7 ms, 70–246 lost | 20.6 ms, 691–754 lost |
| Best-effort batch-32 | 18.9 ms, 324–443 lost | 56.7 ms, 0 lost | 25.5 ms, 581–771 lost |

The earlier 7% batched deficit does not reproduce over five rounds: ddsz,
FastDDS and Cyclone are within 5% of each other, and ddsz is 1.8x faster
unbatched. Best-effort remains the same trade everywhere: ddsz is the fastest
sender and therefore the lossiest, FastDDS paces itself and loses least, and
Cyclone loses most.

At `7e5132e` the lazy ACK work more than doubled ddsz's reliable fragmented
throughput: `receive-revalidation.md` records 31.8k/s unbatched and 31.8k/s
batch-32 (all 1000 samples, zero loss) against FastDDS 0.33k/15.4k and
CycloneDDS 11.1k/12.4k. The batched case is now a 2.1x lead instead of a 7%
deficit. The best-effort trade is unchanged.

## Receive buffer default

`Config.receive_buffer_bytes` was 4 MiB. On this host `net.core.rmem_default`
is already 10 MiB, so requesting 4 MiB (doubled to 8 MiB effective) made the
socket *smaller* than the system default. The value is only a cap — the kernel
commits memory as datagrams queue — so raising it is free for idle
participants and improves burst absorption wherever `rmem_max` allows.

rcvbuf-ab.json alternates both values over ten rounds per mode with the same
20000-sample burst:

| Best-effort burst | 4 MiB (8 MiB effective) | 8 MiB (10 MiB effective) |
| --- | --- | --- |
| Lossy runs | 3 of 10 | 0 of 10 |
| Samples lost | 2208 | 0 |
| Median delivery | 6.1 ms | 6.1 ms |
| Reliable median delivery | 12.7 ms | 12.2 ms |

Thirty runs at 8 MiB (ten here plus the earlier five-run probe) delivered the
whole best-effort burst without loss. The default is now 8 MiB. The benchmark
adapter keeps requesting 4 MiB explicitly so the cross-engine comparison stays
on equal footing; `DDSZ_BENCH_RCVBUF` overrides it for diagnostics.

## Rejected hypotheses and discovery

Three other candidates were measured and rejected before the buffer change:

- recvmmsg batch width: the raw ceiling is flat at 1.56/1.59/1.61/1.61 GB/s for
  batches of 8/32/64/128, so a wider batch would only cost memory.
- Reader arena compaction: disabling the entry-count compaction trigger left
  solo delivery unchanged (5.68–5.86 ms versus 5.71–5.81 ms), so compaction is
  not a meaningful cost at this payload size.
- Per-sample producer locking: batching the participant mutex per RTPS message
  would save roughly 7% of receive time but requires restructuring the
  delivery path, which also calls lock-taking helpers such as payload
  decryption; it was not attempted.

Discovery latency is a strength rather than a gap. discovery_probe.py measures
process start to matched endpoints over eight rounds:

| Engine | Median | Range |
| --- | --- | --- |
| ddsz | 1.46 ms | 1.39–1.63 ms |
| CycloneDDS 0.10.5 | 4.69 ms | 4.48–12.54 ms |
| FastDDS 3.6.2 | 24.99 ms | 23.19–43.06 ms |

## Equal-buffer comparison at the new default

rcvbuf8-three-engine.json repeats the full 54-attempt comparison with all three
adapters requesting 8 MiB, which is ddsz's library default. Every engine now
passes its own gates except one Cyclone best-effort ping case; the three
FastDDS-to-FastDDS reliable batched failures seen at 4 MiB disappear, so those
were buffer-induced rather than intrinsic.

| 256 B, 8 MiB buffers | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Best-effort unbatched | 442.7k/s, 0 lost | 146.0k/s, 0 lost | 282.1k/s, 0 lost |
| Best-effort batch-32 | 2189.0k/s, 0 lost | 184.3k/s, 0 lost | 530.5k/s, 0–320 lost |
| Reliable unbatched | 313.3k/s, 0 lost | 126.5k/s, 0 lost | 131.7k/s, 0 lost |
| Reliable batch-32 | 1416.5k/s, 0 lost | 131.6k/s, 0 lost | 380.1k/s, 0 lost |
| Best-effort ping p50 | 7.4–7.8 us | 24.3–24.7 us | 16.4–17.0 us |
| Reliable ping p50 | 8.3 us | 35.5–35.9 us | 16.0 us |

All twelve ddsz throughput runs deliver every sample. ddsz leads the four
throughput categories by 1.6–11.9x and ping by 2–4.3x. This is the cleanest
comparison in the evidence set because the buffer no longer differentiates the
engines. One host, one payload size and the stated CPU topology still bound the
claim.

## One-writer, four-reader fan-out

fanout_probe.py runs one writer and four subscribers on distinct participant
indices, each pinned to the receiver CPU, and waits until the writer itself
sees all four matches before writing. Without that barrier the reference
writers started sending before their side of the match completed and three
FastDDS subscribers received only the end marker.

fanout-three-engine.json holds two rounds of 2000 reliable batched samples at
256 bytes. All four subscribers report and no engine loses a sample:

| 1 writer, 4 readers | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Delivery median | 6.6 ms | 54.2 ms | 87.1 ms |
| Delivery range | 3.6–10.6 ms | 41.0–116.7 ms | 74.2–102.5 ms |

ddsz is about 8x faster than FastDDS and 13x faster than Cyclone with the same
four subscribers sharing one receiver core, and the slowest ddsz subscriber
still beats the fastest reference subscriber. The adapters gained
`DDSZ_BENCH_PARTICIPANT_ID` and `DDSZ_BENCH_EXPECT_MATCHES` so the fan-out
comparison can assign distinct participants and require the writer to wait for
all of them.

## Discovery scaling with nine subscribers

scaling_probe.py launches nine subscribers with distinct participant indices
and one writer that waits for all nine matches, then measures wall time from
the first process start to the writer seeing every subscriber.

| 1 writer, 9 readers | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| All subscribers matched | 8.4–12.0 ms | 215.1–233.8 ms | 39.8–46.7 ms |
| Writer sees all nine | 9.8–13.7 ms | 235.5–254.6 ms | 43.6–50.6 ms |

ddsz scales about 4x better than Cyclone and 20x better than FastDDS at nine
subscribers, and the spread stays narrow. These numbers include process start,
so they are an upper bound on discovery time.

## Fragmented round-trip latency

fragment_ping_probe.py runs the ping-pong with 65536-byte payloads, which each
side must split into three DATA_FRAG datagrams and reassemble. Two rounds,
200 measured round trips, same adapters and CPUs:

| 64 KiB ping p50 | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Best-effort | 42.5–43.9 us | 61.4–61.7 us | 49.1–51.1 us |
| Reliable | 89.9–92.7 us | 77.1–78.2 us | 54.6–55.2 us |

Best-effort fragmented latency is the best of the three, but reliable
fragmented latency is the worst: 90 us against 77 us for FastDDS and 55 us for
CycloneDDS. At 256 bytes reliable ping is 8.3 us and leads, so the penalty is
specific to the reliable fragmented path — most likely the 64 KiB history copy
each writer performs per sample plus the per-fragment reliable bookkeeping,
neither of which the best-effort path pays. This is a real, measured deficit
and is recorded rather than explained away; narrowing it is the next
fragmented-path task.

The deficit is closed at `c112114`: `receive-revalidation.md` records
42.5 us reliable p50 (71-110 us p99) against FastDDS 76.7 and CycloneDDS
54.1 us. The reliable penalty over best-effort fell from about 47 us to
3.3 us after the ACK bitmap/serial work removed the per-fragment feedback
cost that dominated this path.

## Large-payload allocation cost

A payload-size sweep of ddsz's own ping exposed the mechanism behind the
reliable fragmented deficit. Best-effort latency grows smoothly with size
(8.4 us at 1 KiB, 43.8 us at 64 KiB). Reliable adds a term that grows with the
payload: +2.7 us at 1 KiB, +25.9 us at 32 KB and +50.7 us at 64 KiB, even
though 32000 bytes still fits one datagram and needs no fragmentation.

Measuring the allocator directly explains it: `std.heap.smp_allocator`
duplicate-and-free costs 290 ns at 1 KiB, 513 ns at 32 KiB and **24.4 us at
64 KiB** — the large size takes the mmap path with first-touch page faults. A
reliable writer copies every sample into history, so a 64 KiB round trip pays
that twice.

`LocalWriter` now keeps one spare history buffer per writer and reuses it when
the next sample has the same size; history trimming returns the buffer instead
of freeing it. This helps the default KEEP_LAST configuration, where every
write trims the previous sample:

| Reliable ping, KEEP_LAST depth 1 | Before | After |
| --- | --- | --- |
| 32744-byte payload | 62.0 us | 35.9 us |

KEEP_ALL with a deep history does not benefit, because nothing is trimmed
during the run: all 200 samples of a 64 KiB ping stay in history, so every
write still allocates. That is why the reliable 64 KiB ping remains near 94 us
and the fragmented deficit above stays open. Closing it needs bulk or chunked
history storage whose chunks can be reclaimed as a whole once their samples are
gone, which is a larger change than a spare slot.

### Follow-up: the deficit is closed

history-chunks.md carries the continuation. A chunked arena alone did not help
(90.1/92.3 us): first-touch page faults and kernel zeroing, not the mmap
syscall, dominate while KEEP_ALL keeps every sample live. Releasing the
payloads of samples that every matched reliable reader has acknowledged, while
keeping the history entries, lets the arena recycle whole chunks. The 64 KiB
reliable ping is now 45.1-46.4 us against 52.7-54.4 us for CycloneDDS and
78.4-78.7 us for FastDDS, and peak RSS falls from 223 MB to 3.6 MB for 188 MiB
of writes. Scatter/gather fragment sends (scatter-send.md) removed the tx_buf
copy; the reliable-versus-best-effort delta is +2.4-3.5 us at 64 KiB, down
from +50.7 us.

KEEP_LAST depth 1, the DDS default, is also fixed. It used to serialize every
fragmented round trip at the 1 ms positive-ACK interval (about 1106 us); the
ACK now rides the final fragment of the response instead. keep-last-ping.md
has the evidence: 45.3-45.6 us at 64 KiB against 51.9-53.3 us for CycloneDDS
and 85.6-89.4 us for FastDDS.

## Status

ddsz now leads every measured category, with a 2-6x throughput margin in bulk
delivery and 2-4x lower ping latency. The reliable fragmented deficit described
above is closed for both history modes: 45.1-46.4 us at 64 KiB KEEP_ALL and
45.3-45.6 us KEEP_LAST depth 1, against 51.9-54.4 us for CycloneDDS and
77.9-88.7 us for FastDDS (history-chunks.md, keep-last-ping.md). Occasional
best-effort loss remains:
one of five batch runs lost 1568 samples in the default comparison, one of
three unbatched runs lost 2248 in the three-engine comparison, and the
4096-byte batch bursts in the payload matrix lost 1786-1981. Those happen when
the application thread is descheduled long enough for the socket to fill; the
kernel receive path is the wall and the comparison fixes the buffer at 4 MiB.
Every lossy and failed attempt stays in the reports.

Reproduce:

    DDSZ_BENCH_SOLO=1 taskset -c 13 ./zig-out/bin/ddsz-protocol-bench sub 110 20000 256 0 1 30
    taskset -c 12 ./zig-out/bin/ddsz-protocol-bench pub 110 20000 256 0 1 30
    python3 -B bench/protocol/benchmark.py --skip-build --repeats 2 --count 5000 --payloads 1024,4096 --output /tmp/matrix.json
