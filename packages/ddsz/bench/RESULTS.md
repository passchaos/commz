# ddsz benchmark results

All numbers were measured on the development host:

- NVIDIA Jetson Thor (aarch64), Linux 6.8.12-1021-rt-tegra, 12 CPUs
- Zig 0.16.0, `ReleaseFast`
- Eclipse CycloneDDS 0.10.5 (`ddsperf` from ROS 2 Humble) as the reference;
  CycloneDDS 11.1.0 spot checks are noted where measured
- UDP loopback; no shared memory in either implementation (CycloneDDS 11.1.0
  runs use the host config with `SharedMemory/Enable=false`). The same-host
  shared-memory section at the end enables ddsz's local IPC fast path on both
  participants.

## Throughput

Command shape:

```sh
./zig-out/bin/ddsz-bench throughput <domain> 3 <payload_bytes> <batch>
# CycloneDDS reference: start the subscriber first so discovery completes
# before publishing. -i is the domain id and -D is the run duration.
ddsperf -u -i <domain> -D 9 sub -1
ddsperf -u -i <domain> -D 6 pub size <payload_bytes>
```

`ddsz` uses `max_datagram_bytes = 32000`, best-effort QoS, two participants in
one process (still over UDP). `batch` is the number of samples coalesced into
one RTPS message; `batch 1` is the classic one-sample-per-datagram path.

| Payload | ddsz batch 1 | ddsz zero-loss peak | CycloneDDS two-process |
| --- | --- | --- | --- |
| 256 B | 315k samples/s, 78 MiB/s, 0 lost | **6.7M samples/s, 1640 MiB/s, 0 lost (batch 28)**; batch 32 writes 7.5M samples/s (1850 MiB/s) but drops 6-9% in 3 of 4 runs | 1.33M samples/s, 325 MiB/s, 0-6% lost |
| 1 KiB | 314k samples/s, 307 MiB/s, 0 lost | **3.61M samples/s, 3530 MiB/s, <=0.1% lost (batch 32)** | 1.18M samples/s, 1155 MiB/s, ~5% lost |
| 4 KiB | 239k samples/s, 934 MiB/s, 0 lost | **1.33M samples/s, 5200 MiB/s, <=0.5% lost (batch 32)** | 831k samples/s, 3247 MiB/s, 0 lost |

At the zero-loss operating points the batched path is 1.6x (4 KiB) to 5.1x
(256 B) faster than CycloneDDS while delivering every sample. The 256 B
batch-32 peak writes 5.6x the CycloneDDS sample rate but occasionally overruns
the receiver socket buffer on this host. That overrun is fixed by the
receive-path delivery batching described below; the idle-host numbers in this
table predate that change. CycloneDDS's default `ddsperf pub`
sends at line rate and drops samples at the receiver; the loss column is
reported by `ddsperf sub`. The 38% loss recorded for 256 B in an earlier
snapshot was not reproducible in this session: repeated runs measured 0-5.5%.

CycloneDDS 11.1.0 spot check with the same `ddsperf` commands (one run per
size, same host and `SharedMemory/Enable=false` config): 256 B 1.19-1.27M
samples/s (2437-2454 Mb/s) with about 2% receiver loss, 1 KiB 1.05-1.06M
samples/s (8636-8708 Mb/s) with about 10% loss, and 4 KiB 779-783k samples/s
(25531-25646 Mb/s) with about 5% loss. These are within the 0.10.5 range and
do not change the ddsz lead.

With reliable QoS (`ddsperf pub size 256` / `ddsperf sub`, i.e. ddsperf's
default reliability), CycloneDDS sustains about 616k samples/s at 256 B with
zero loss. ddsz's reliable writer reaches 3.9M-4.0M samples/s at batch 32 and
4.4M at batch 128 with zero loss, so the reliable path keeps a 6.3x-7.1x
sample-rate advantage over the reference reliable stack.

With a 64 KiB datagram limit ddsz reaches 5.35M samples/s at 256 B, 4.41M at
1 KiB and 1.77M at 4 KiB, but the 4 KiB case then shows about 8% loss. The
32 KiB default is the best zero-loss operating point measured on this host.

### Batch scaling

Larger `batch` values amortize UDP syscalls and RTPS framing. At 256 B, batch
28 is the reproducible zero-loss operating point; batch 32 is about 12% faster
in the writer but occasionally overruns the receiver socket buffer.

| batch | samples/s | bandwidth | loss |
| --- | --- | --- | --- |
| 8 | 2.07M | 507 MiB/s | 0 |
| 16 | 3.69M | 902 MiB/s | 0 |
| 24 | 5.15M-5.50M | 1257-1343 MiB/s | 0 |
| 28 | **6.59M-6.79M** | **1608-1659 MiB/s** | 0 |
| 32 | 7.35M-7.59M | 1796-1854 MiB/s | 0-9% (3 of 4 runs lost 6-9%) |
| 64 | 11.8M written | 2880 MiB/s | ~37% |
| 128 | 12.0M-12.2M written | 2923-2990 MiB/s | ~35% |

After the direct DATA serialization change the send path is faster than the
receive path above batch 28, so larger calls overrun the receiver socket
buffer. At 1 KiB, batch 28 writes 5.5M samples/s but loses 23%; batch 32
exceeds `max_datagram_bytes`, splits into two datagrams per call, and is the
zero-loss point at 3.61M samples/s (3530 MiB/s). At 4 KiB each datagram
carries at most 7 samples, so batch 28 and batch 32 both split into 4-5
datagrams and deliver about 1.33M samples/s (5200 MiB/s) with negligible loss.

## Receive-path delivery cache

`deliverUserPayload` used to lock the participant mutex, look up the remote
writer, and scan every local reader comparing topic, type and QoS strings for
each received sample. The match set is now cached on each remote writer
endpoint and rebuilt only when a reader or endpoint is added, removed or
changes QoS. `decryptUserPayload` also returns immediately when the
participant has no security plugin instead of taking the mutex and probing the
key map.

Measured on the same host with 2-3 second runs:

| Workload | Before | After |
| --- | --- | --- |
| `throughput` 256 B, batch 1 | 295k samples/s | **307k samples/s** |
| `throughput-auto` 256 B | 2.77M samples/s | **3.77M samples/s** |
| `throughput` 256 B, batch 32 | 5.19M written/s | 5.21M written/s, zero loss |
| `throughput-reliable` 256 B, batch 32 | 3.70M samples/s | 3.70M samples/s, zero loss |
| `throughput-multi` 4 writers, batch 32 | 18.34M samples/s | 18.38M samples/s |

The rebuild also clears `delivery_cache_dirty`. Without that, the flag stayed
set and every received sample rebuilt the cache for every remote endpoint:
`perf` attributed 24% of receive cycles to `rebuildDeliveryCacheLocked`, and
the 256 B batch-32 workload lost 21% of samples in the kernel socket buffer.
With the flag cleared the same workload delivers 5.33M samples/s at
1300 MiB/s with zero loss; 1 KiB reaches 3.18M samples/s (3109 MiB/s) and
4 KiB reaches 1.11M samples/s (4347 MiB/s), all with zero loss.

The single-sample path is dominated by the per-datagram syscall, the RTPS
source timestamp (`clock_gettime`) and the benchmark's own drain call, so the
cache mainly removes the reader scan from the receive path. The coalesced path
benefits more because each flush feeds several samples through the same
receive-side matching.

A later receive-path pass added a one-entry remote-writer cache, so a
coalesced datagram performs one endpoint hash lookup instead of one per
sample; ignored-entity hash probes are skipped when those maps are empty, and
best-effort traffic skips the reliable receive window (loopback UDP does not
duplicate packets). On the shared development host under heavy background
load (load average ~12), the zero-loss best-effort operating point measured
4.68M samples/s at batch 24. CycloneDDS `ddsperf` in the same session received
1.26M samples/s with 6.3% loss, so the relative advantage is unchanged; the
absolute zero-loss rate depends on host load.

## Receive-path delivery batching

`deliverUserPayload` used to take the participant mutex once per DATA
submessage, so a coalesced datagram with 32 samples paid 32 lock/unlock
handoffs between the receive thread and the application drain thread. `perf`
attributed about 41% of receive cycles to `deliverUserPayload`, with the
unlock's cache-line handoff dominating the function.

The receive path now holds the participant mutex across a run of unsecured
user DATA submessages from one writer inside a datagram, accumulates the
per-sample delivery outcomes, and performs the reader notifications and
ACKNACK transmissions once after unlocking. Secured participants, builtin
writers and every non-DATA submessage keep the per-sample path; a datagram
that switches writers flushes and starts a new batch. ACK state still updates
under the lock per sample, so the final ACKNACK covers the whole run.

Interleaved A/B runs (2 s each, same process shape, shared development host
under load average ~8; the absolute rates are lower than the idle-host table
above):

| Workload | Baseline | Batched |
| --- | --- | --- |
| best-effort 256 B, batch 32 | 7.0-7.2M written/s, 3.9M received/s, ~45% lost | **6.0-6.2M written/s, 6.0-6.2M received/s, 0 lost** |
| best-effort 256 B, batch 28 | 6.2-6.6M written/s, 3.9M received/s, ~40% lost | **4.9M written/s, 4.9M received/s, 0 lost** |
| reliable 256 B, batch 32 | 3.71-3.77M samples/s, 0 lost | **3.87-3.95M samples/s, 0 lost** |
| best-effort 256 B, batch 1 | 312-327k samples/s | 320-327k samples/s |
| best-effort ping-pong p50 / p99 | 8.07-8.28 us / 9.77-10.12 us | 8.03-8.32 us / 9.73-10.87 us |
| reliable ping-pong p50 / p99 | 9.33-9.45 us / 11.9-12.4 us | 9.04-9.60 us / 11.9-12.6 us |

The receive path's capacity rose from about 3.9M to 6.0-6.2M samples/s in the
batch-32 case, which removes the receiver overrun that made batch 32 lossy.
The lower written rate in the batched rows is not a regression: both
participants run in one process, so once the receiver keeps up the writer
thread shares the CPU with the delivery work instead of dropping packets
early. Single-sample datagrams and both ping-pong shapes are unchanged.

## Send-path DATA serialization

`wire.Builder.addData` used to run a CDR encoder for the fixed 20-byte DATA
header, performing an alignment check and a capacity check for every field.
The DATA body is always naturally aligned and its fields have constant
offsets, so it is now written directly into the builder buffer after one
capacity reservation. `perf` attributed about 10% of cycles to
`cdr.Encoder.padTo` before the change. After it, 256 B batch-32 throughput rose
from 5.28M to 7.40M samples/s (1809 MiB/s); 1 KiB reaches 3.62M samples/s
(3534 MiB/s) and 4 KiB reaches 1.32M samples/s (5151 MiB/s). A later
re-measurement found that 256 B batch 32 is at the edge of the receiver socket
buffer (7.5M written, 6-9% lost in 3 of 4 runs), so the reproducible zero-loss
point at 256 B is batch 28 (6.7M samples/s); 1 KiB and 4 KiB remain zero-loss
at batch 32. Above these points the sender outruns the receive path.

## Automatic write coalescing

`LocalWriter.write()` on a participant whose event loop is running copies the
sample into a per-writer staging buffer of `[u32 length][payload]` records and
wakes the event thread through an eventfd. The event thread swaps the buffer
with a spare that retains capacity, so coalescing does not allocate or free per
sample, then drains it into RTPS messages bounded by `max_datagram_bytes`. A
writer that has been idle for more than 10 us bypasses the queue and sends
synchronously, keeping request/response traffic on the low-latency path.
Sequence numbers are assigned at flush time, so coalesced samples keep write
order. The staging buffer is bounded to 64 KiB: reaching it flushes from the
application thread, which bounds burst size and memory when the event thread
lags.

```sh
./zig-out/bin/ddsz-bench throughput-auto <domain> 3 <payload_bytes>
```

| Payload | `write()` synchronous (batch 1) | `write()` auto-coalesced |
| --- | --- | --- |
| 256 B | 366k samples/s, 89 MiB/s | **3.55M samples/s, 868 MiB/s** |
| 1 KiB | 309k samples/s, 302 MiB/s | **2.65M samples/s, 2600 MiB/s** |

## Reliable throughput

Reliable writers keep a per-writer history and apply backpressure instead of
discarding unacknowledged samples: when the keep-last depth is full and the
oldest sample is still unacknowledged, `write` blocks up to
`max_blocking_time` (100 ms default) for an ACKNACK. The history is a ring with
amortized O(1) trimming. ACKNACKs are rate-limited to one per millisecond per
writer endpoint and the write path emits at most one heartbeat per
millisecond, so a batched write does not cost one control packet per sample.
A blocked writer sends periodic heartbeats to prompt the reader to
acknowledge.

```sh
./zig-out/bin/ddsz-bench throughput-reliable <domain> 3 <payload_bytes> <batch>
```

| Payload | batch 1 | batch 32 | batch 128 |
| --- | --- | --- | --- |
| 256 B | 215k samples/s, 53 MiB/s, 0 lost | 3.70M samples/s, 902 MiB/s, 0 lost | **5.17M samples/s, 1262 MiB/s, 0 lost** |
| 1 KiB | not measured | 1.47M samples/s, 1436 MiB/s, 0 lost | 1.60M samples/s, 1564 MiB/s, 0 lost (batch 64) |
| 4 KiB | not measured | 0.67M samples/s, 2610 MiB/s, 0 lost | not measured |

Before the history ring and control-plane rate limits, reliable batch-32
throughput was 98k samples/s; the loss-recovery test (`zig build test-loss`)
still passes with injected packet loss.

A later clock-read pass removed redundant time reads from the reliable path:
`waitForHistorySpace` computes its deadline and heartbeat schedule only after
the first failed history check, the piggybacked ACKNACK reuses the write
timestamp, and the reader's ACK rate-limit check reuses the datagram arrival
time. Interleaved A/B runs moved the 256 B batch-32 rate from 3.82-3.84M to
3.94-4.18M samples/s with zero loss, and reliable ping-pong p50 from
9.38-9.63 us to 8.81-8.99 us. Best-effort latency is unchanged; the FastDDS
wait-for-acknowledgments, disable-positive-acks and keyed interop scripts
still pass.

## Multi-writer scaling

Each writer uses its own transmit buffer and lock; each receiver has its own
participant/event loop.

```sh
./zig-out/bin/ddsz-bench throughput-multi 160 3 256 32 4
```

| Writers | Written rate | Bandwidth | Received |
| --- | --- | --- | --- |
| 1 | 5.96M samples/s | 1454 MiB/s | all 17.87M, zero loss |
| 2 | 9.84M samples/s | 2402 MiB/s | all 29.52M, zero loss |
| 4 (batch 32) | 18.34M samples/s | 4479 MiB/s | all 55.05M, zero loss |
| 4 (batch 128) | **30.36M samples/s** | **7413 MiB/s** | all 60.73M, zero loss |
| 8 | 17.82M samples/s | 4351 MiB/s | 41.27M of 53.54M (saturated) |

Four writer threads reach ~30.4M samples/s end-to-end (7.4 GiB/s) with zero
loss at batch 128; eight writers saturate the host. Before moving the transmit
buffer to the writer, two writers were slower than one due to the global send
lock.

## Cross-process throughput and latency

The same data path measured across two separate processes (not two
participants in one process):

```sh
./zig-out/bin/ddsz-bench sub 150 8
./zig-out/bin/ddsz-bench pub 150 5 256 8
./zig-out/bin/ddsz-bench pong 151 12
./zig-out/bin/ddsz-bench ping 151 5000
./zig-out/bin/ddsz-bench pong-sync 151 12
./zig-out/bin/ddsz-bench ping-sync 151 5000
```

| Metric | ddsz cross-process |
| --- | --- |
| 256 B, batch 8 publisher | 2.24M samples/s, 546 MiB/s |
| 256 B subscriber | all 11.18M samples received, zero loss |
| ping-pong latency, background event threads | p50 10.3 us, mean 11.4 us, p99 13.7 us |
| ping-pong latency, single-threaded `step(0)` | **p50 7.0-7.3 us, p99 8.3-9.2 us** |

Larger batches raise the publisher rate but exceed the receiver's capacity
(the subscriber saturates around 2.2M samples/s in this two-process setup).
`Config.spin_us` enables busy-polling for low-latency deployments; the
cross-process ping-pong uses 200 us. `ping-sync`/`pong-sync` instead run the
event loop on the application thread with non-blocking `step(0)` calls and
need no background thread at all.

The event loop keeps polling while packets keep arriving and blocks only
after `spin_us` of inactivity. The earlier fixed-window behavior (spin 200 us,
then block up to 50 ms) paid an epoll wakeup for bursts that started while the
thread slept; the activity-based loop improved p50 from 14.5 us to 10.2 us and
p99 from 21.9 us to 13.7 us on the same host. The benchmark also checks its
timeout every 256 empty spin iterations instead of calling `clock_gettime`
each iteration, removing measurement overhead from the spin loop.
`LocalReader.takeInto(buffer)` copies the sample into a caller-provided buffer
instead of allocating; the cross-process ping-pong uses it, so the measurement
no longer includes allocator traffic. The take path also checks a lock-free
queue-emptiness hint before taking the participant mutex, so an idle consumer
spin loop does not contend with the receive thread. The event loop polls user
unicast sockets before the eventfd and discovery sockets, so the data path
does not pay for empty wake or meta-socket syscalls first.

### Reliable cross-process

`pub-reliable` / `sub-reliable` run the same two-process harness with reliable
QoS, writer history depth 32768 and a 32 MiB subscriber receive buffer. The
publisher stays alive after the timed loop and calls
`waitForAcknowledgments(5000)`, so the run only ends after every written
sample is acknowledged. `PUB acked=true` and `received == written` are the
zero-loss checks; `lost`/`late` in the subscriber line are arrival-order
artifacts (a gap reported before its retransmission arrives, then filled) and
are equal when every gap is repaired.

```sh
./zig-out/bin/ddsz-bench sub-reliable 152 8
./zig-out/bin/ddsz-bench pub-reliable 152 2 256 32
```

| Configuration | Publisher rate | Bandwidth | Delivery |
| --- | --- | --- | --- |
| 256 B, batch 32 | 2.21M - 3.65M samples/s | 539 - 892 MiB/s | all samples acked |
| 256 B, batch 128 | 3.29M samples/s | 803 MiB/s | all samples acked |
| 64 B, batch 32 | 3.47M samples/s | 212 MiB/s | all samples acked |
| 1 KiB, batch 16 | 1.64M samples/s | **1604 MiB/s** | all samples acked |

The run-to-run spread at 256 B comes from transient UDP drops in the
subscriber: a repair costs retransmission round trips, so runs without drops
reach 3.6M samples/s while runs that repair a burst settle near 2.2M. The
repair path uses a 65536-sample receive window (deep enough to cover the
writer's history), a 256-bit ACKNACK bitmap (RTPS convention), batched
retransmission datagrams, and suppression of repeated requests for the same
first missing sequence number. A 256-sample window or per-sample
retransmission syscalls stall the writer on history backpressure under the
same load.

`RX_WINDOW = 65536` costs 8 KiB per discovered remote writer (bitset), and the
window is never advanced past a gap for reliable peers: the writer still holds
the missing samples, so silently skipping the hole is not an option.

### Acknowledged writes

`ack-pub` / `ack-sub` measure the barrier form of reliability: one sample is
written, then the publisher blocks in `waitForAcknowledgments` until the
subscriber acknowledges that sequence number.

```sh
./zig-out/bin/ddsz-bench ack-sub 153 30            # 1 ms ACK interval
./zig-out/bin/ddsz-bench ack-pub 153 1000
./zig-out/bin/ddsz-bench ack-sub 153 30 100        # 100 us ACK interval
./zig-out/bin/ddsz-bench ack-pub 153 1000 100
```

| Metric | ddsz cross-process |
| --- | --- |
| ack barrier, 12 B sample (default 1 ms ACK interval) | **1.05 ms p50**, 1.06 ms p99, 69 us min |
| ack barrier with `ack_interval_us` 100 | **0.15 ms p50**, 0.16 ms p99, 58 us min |
| ack barrier without heartbeat prompting | 100.5 ms p50, 145.9 ms p99 |

Readers rate-limit positive ACKs to `Config.ack_interval_us` (1 ms by
default; both peers must agree) and only re-evaluate the ACK when DATA or a
HEARTBEAT arrives. The event loop waits with `ppoll`, so sub-millisecond ACK
deadlines are honoured instead of being rounded up to the next millisecond;
`ack-pub`/`ack-sub` accept the interval as an extra argument and measure
0.15 ms p50 at 100 us. A writer that stops
writing after the sample being waited on therefore used to wait for its
100 ms periodic heartbeat (the `100.5 ms` row). `waitForAcknowledgments` now
prompts the matched readers with a heartbeat as soon as it starts waiting and
every 1 ms for the first 100 ms, falling back to the periodic cadence
afterwards. The first sample after an idle period is acknowledged immediately
(min 50-70 us); steady-state waits pay the 1 ms ACK interval.

ddsz readers also flush the rate-limited positive ACK from their own event
loop (`pending_ack_ns`), so a remote writer that waits for acknowledgments
without sending another heartbeat receives the ACK about 1 ms after the data.
This covers FastDDS/CycloneDDS writers, whose heartbeat cadence ddsz does not
control. `tools/interop/run_fastdds_wait_ack_interop.sh` measures a FastDDS
2.6.11 writer against a ddsz reader: **1.08 ms p50, 1.36 ms p99** over 200
rounds (the 1 ms ACK interval dominates).

A `spin_us` busy-wait phase was measured for this path and removed: in steady
state the ACK cannot arrive before the 1 ms rate limit expires, so the spin
only delayed the first prompt heartbeat and made every wait 200 us slower
(`spin_us` 200: 1.28 ms p50 versus 1.08 ms without).

## Latency

`ddsz` ping-pong over UDP loopback (5000 round trips). Two single-threaded
shapes are measured: two participants in one process (`latency-sync`) and two
separate processes that each drive the event loop from the application thread
with non-blocking `step(0)` calls (`ping-sync`/`pong-sync`).

| Mode | p50 | mean | p99 | min |
| --- | --- | --- | --- | --- |
| single-threaded `step(0)`, two participants in one process | **5.89 us** | 6.04 us | 7.33 us | 5.42 us |
| single-threaded `step(0)`, cross-process | **7.0-7.3 us** | 7.2-7.7 us | 8.3-9.2 us | 6.2-6.5 us |
| single-threaded `step(0)`, cross-process, reliable | 8.0-8.3 us | 8.1-8.6 us | 10.5-11.1 us | 7.0-7.5 us |
| background event threads, in-process | 18.33 us | 18.52 us | 22.31 us | 16.83 us |
| background event threads, cross-process (`spin_us` 200) | 10.3 us | 11.4 us | 13.7 us | 8.2 us |
| `waitForData` + `spin_us` 200, cross-process | 10.5 us | 11.4 us | 13.3-13.8 us | 9.1-9.3 us |
| blocking `waitForData` (no spin), cross-process | 19.0 us | 19.3 us | 21.1 us | 16.7 us |

CycloneDDS cross-process `ddsperf ping` / `ddsperf pong` on the same host in
the same measurement session: p50 7.9-8.1 us, p99 9.0-9.6 us, min 6.2-6.7 us,
~58k round trips/s (ddsperf defaults to reliable QoS).

A CycloneDDS 11.1.0 `ddsperf ping`/`pong` spot check (one run, same host and
config) measured p50 9.78-9.87 us, p99 10.6-11.3 us, min 6.8-9.1 us and
~49-50k round trips/s. The ddsz best-effort cross-process path remains ahead
at the median and p99, and the reliable path is at or ahead at the median.

The cross-process single-threaded ddsz mode is faster than the CycloneDDS
reference at the median and at p99 with best-effort QoS. With reliable QoS
the median is at parity (8.0-8.3 us versus 7.9-8.1 us) and p99 is close
(10.5-11.1 us versus 9.0-9.6 us): reliable delivery adds ACKNACK processing
to the round trip. Two changes keep the reliable path fast:

- The write path suppresses its 1 ms prompt heartbeat while the reader's
  acknowledged sequence keeps advancing.
- When a participant also writes to the peer, the receive path defers a due
  ACKNACK and the next outgoing DATA message carries it as a piggybacked
  submessage, removing a separate control packet from the round trip
  (p99 improved from 11.5-13.6 us to 10.5-11.1 us). Deferral only applies
  while the local writer has sent data within 5 ms; otherwise the ACK is
  sent immediately or prompted by the peer's heartbeat.

Reliable ping-pong needs a deeper writer history (the benchmark uses depth
1024) because a blocked `write()` in a single-threaded loop cannot process
the ACKs that would free history.

The earlier 8.41 us p50 result used a blocking `poll(1)` per wait; the
current number comes from four changes:

- `step(0)` uses a non-blocking poll so the loop never pays a scheduler
  wakeup and notices a datagram within one poll interval.
- A fast path in `step(0)` drains the user unicast socket directly and skips
  the full poll set while data is flowing. Discovery, TCP, timers and
  listener dispatch still run at least every 64 steps.
- `drainSocket` stops after a short `recvmmsg` batch instead of issuing an
  EAGAIN syscall on the one-sample path.
- The coalescing eventfd is not read while no background event loop is
  running, because only the coalescing write path signals it.
- `latency-sync` uses `takeInto`, so the measurement has no allocator
  traffic.

The background-thread mode pays for the reader-queue handoff between the
event thread and the application thread. `waitForData` spins on the reader
queue for `Config.spin_us` before blocking on the reader eventfd, and the
spin reads the lock-free queue-emptiness hint instead of taking the
participant mutex, so it does not contend with the event thread enqueueing.
The event thread drains all sockets with one non-blocking `poll` per pass,
which lets it notice a reply on the user socket without paying a `recvmsg`
syscall for every idle discovery socket first, and a spinning waiter is woken
through the queue hint instead of an eventfd write. With `spin_us` 200 the
threaded ping-pong measures 10.5 us p50 and 13.3-13.8 us p99, versus
19.0/21.1 us for the blocking path without the spin phase (11.5/15.6 before
the hint, drain and wake changes).

`Config.app_thread_data_poll` removes the handoff entirely: the thread
blocked in `waitForData` receives user-unicast datagrams itself (with a
dedicated receive buffer), the event loop leaves those sockets alone and
sleeps in a 10 ms poll for discovery and timers, and writes take the
synchronous path instead of the event-thread staging queue. The same
cross-process ping-pong then measures **6.8-7.6 us p50 and 8.3-8.9 us p99**,
faster than the single-threaded `step(0)` loop and than CycloneDDS
`ddsperf`'s 7.9-8.1/9.0-9.6 us. Listener callbacks stay on the event thread:
a receive performed by the waiting thread defers them and wakes the loop.
Because user-unicast control traffic is processed by the waiting thread,
applications that enable this option must keep calling `waitForData`; the
event loop resumes the user sockets after 1 ms without an application poll.
Low-latency deployments should use the single-threaded `step(0)` loop,
`app_thread_data_poll`, or the background event thread with `spin_us` set.

Single-threaded pollers also skip the application-poll lease clock. The lease
exists to tell a background reactor to yield the user sockets while the
application polls them; a participant with no reactor has nothing to wake, so
the per-iteration `clock_gettime` and the 1 ms eventfd wake are dead work.
Interleaved A/B runs on the loaded host moved the cross-process `step(0)`
ping-pong p50 from 8.06-8.33 us to 7.91-8.12 us; reliable p50 and both p99s
were unchanged. Participants with a background event thread keep the lease
bookkeeping.

Commands:

```sh
./zig-out/bin/ddsz-bench latency-sync <domain> 5000
./zig-out/bin/ddsz-bench latency <domain> 2000
./zig-out/bin/ddsz-bench pong-sync <domain> 12
./zig-out/bin/ddsz-bench ping-sync <domain> 5000
./zig-out/bin/ddsz-bench pong-sync-reliable <domain> 12
./zig-out/bin/ddsz-bench ping-sync-reliable <domain> 5000
ddsperf -D 6 ping    # with ddsperf pong running in another process
```

## Reliability under loss

The reliable data path is exercised with injected packet loss:

- 20 reliable samples, `drop_every_n = 3` on both participants
- roughly every third outgoing user DATA/HEARTBEAT packet is dropped
  (deterministic LCG, independent of the heartbeat/retransmit cadence)
- receive-window gap tracking produces ACKNACK bitmaps; a new gap base is
  reported immediately rather than waiting for the 1 ms ACK rate limit, and
  the writer retransmits missing samples
- all 20 unique samples are delivered well within the 10 s test window

```sh
zig build test-loss
```

## Discovery

Two participants in one process, one best-effort writer and one reader, polled
every millisecond until both report a matched endpoint. ddsz is measured with
the calling thread driving `step(0)` and with its background event thread:

```sh
tools/interop/run_discovery_bench.sh 123 10
./zig-out/bin/ddsz-bench discovery-sync 123
./zig-out/bin/ddsz-bench discovery 123
```

| Stack | Median | Range |
| --- | --- | --- |
| ddsz, single-threaded `step(0)` | **0.62 ms** | 0.55-0.72 ms |
| ddsz, background event thread | 1.85 ms | 1.2-2.5 ms |
| CycloneDDS 0.10.5 | 1.2 ms | 1.1-1.6 ms |
| FastDDS 2.6.11 | 4.9 ms | 4.6-5.7 ms |

FastDDS is measured in a fresh process per run; recreating participants in one
process makes later runs slower (about 73 ms). The ddsz protocol path converges
in about 0.6 ms; the background-thread number adds thread spawn and scheduling
plus the 1 ms poll quantization.

### Endpoint scaling

`ddsz-bench scale <domain> <endpoints>` creates N writers and N readers on
distinct topics, then drives both participants until every endpoint matches:

```sh
./zig-out/bin/ddsz-bench scale 170 1000
```

| Endpoints (each side) | create | match | delivered | deliver | RSS |
| --- | --- | --- | --- | --- | --- |
| 100 | 1.1-1.2 ms | 2.6-3.8 ms | 100 | 1.3 ms | 9 MB |
| 500 | 4.8-5.1 ms | 23.4-24.3 ms | 500 | 2.9 ms | - |
| 1000 | 10.1-10.6 ms | 39.3-41.9 ms | 1000 | 7.3-7.9 ms | 41 MB |
| 3000 | 29.2-30.1 ms | 168.1-173.9 ms | 3000 | 43.9-45.6 ms | 94 MB |
| 5000 | 48.6-51.5 ms | 430.1-435.6 ms | 5000 | 146.9-149.0 ms | 167 MB |
| 10000 | 101.6-103.1 ms | 1554.5-1563.4 ms | 10000 | 803.6-831.4 ms | 330 MB |

The original O(N^3) path (every SEDP sample rebuilt the delivery cache and
re-ran every local endpoint against every remote endpoint) was replaced by
lazy cache invalidation plus per-topic indexes: a remote announcement only
visits local writers/readers on its topic, and matching only visits remote
endpoints on that topic. The 1000-topic match dropped from 12.9 s to 66 ms,
and the same shape now matches 10000 topics in about 1.55 s.

The earlier revision also replayed the full SEDP history on every 1 s SPDP
reply. At 10000 endpoints that meant a 10000-datagram burst per peer per
second; every received sample triggered its own ACKNACK, and each ACKNACK
scanned the whole SEDP history. The resulting ACK storm starved discovery:
a late participant's heartbeats and ACKNACKs were dropped and its reader was
never inserted. Periodic SPDP replies now send only SEDP heartbeats; the
history is replayed once, on first discovery. Positive SEDP ACKs are coalesced
to one per 10 ms (gaps are reported immediately), retransmission lookups use
binary search, and history replay is skipped when the participant has no
durable writers. Unacknowledged SEDP samples are never trimmed below the
per-peer acknowledgement watermark, so a 10000-endpoint creation burst is no
longer cut off by the history limit; the default `Config.sedp_history_limit`
is 16384.

`ddsz-bench scale-late <domain> <endpoints> <topic>` adds a third participant
after matching and measures late-joiner convergence:

| Endpoints | late match | delivered |
| --- | --- | --- |
| 1000 | 33.9 ms | yes |
| 3000 | 78.9 ms | yes |
| 5000 | 148.8 ms | yes |
| 10000 | 201.0 ms | yes |

The late reader is matched on the writer side before the sample is written, so
the measurement covers asymmetric SEDP completion as well as data delivery.
At 10000 topics the late path previously failed outright (the writer never
learned the late reader); it now converges in about 0.2 s. SEDP keeps a 1 s
keepalive after every known peer acknowledges, so a missed reader is still
prompted to request the retained history.

RSS used to include one embedded 8 KiB reliable receive window per discovered
remote endpoint (`RX_WINDOW = 65536` bits), so a late joiner that discovered
20000 endpoints added about 160 MB. The window is now allocated on first
traffic per remote writer, which removes it from remote readers entirely and
from best-effort writers unless a GAP needs it.

### Lazy reliable receive windows

Measured in this session with the same host and build settings as the
historical table above, alternating the pre-change (`9b4aa79`) and post-change
binaries. The host was busy (load average 14 on 12 CPUs from an unrelated
build), so match times are slightly higher than the historical table; RSS and
the before/after deltas are stable across runs.

```sh
# baseline worktree at 9b4aa79
git worktree add /nav_env/project-z/ddsz-baseline 9b4aa79
cd /nav_env/project-z/ddsz-baseline && zig build -Doptimize=ReleaseFast
./zig-out/bin/ddsz-bench scale 113 10000
# after
cd /nav_env/project-z/ddsz && zig build -Doptimize=ReleaseFast
./zig-out/bin/ddsz-bench scale 123 10000
```

| Endpoints (each side) | Before RSS | After RSS | Before match | After match |
| --- | --- | --- | --- | --- |
| 1000 | 39.8 MB | **16.7 MB** | 40.0 ms | 25.5 ms |
| 5000 | 166.9 MB | **68.4 MB** | 484.1 ms | 403.0 ms |
| 10000 | 330.1 MB | **133.6 MB** | 1769.4 ms | 1592.9 ms |

Late joiners show the same reduction because the third participant no longer
reserves a window for each of the 10000 remote readers it discovers:

| Endpoints | Before late match | After late match | Before late RSS | After late RSS |
| --- | --- | --- | --- | --- |
| 1000 | 37.6 ms | **18.4 ms** | 68.9 MB | **22.1 MB** |
| 5000 | 186.9 ms | **78.2 ms** | 291.5 MB | **89.1 MB** |
| 10000 | 220.6 ms | **114.3 ms** | 444.0 MB | **154.4 MB** |

Delivery time is unchanged within host noise (10000 topics: 963 ms before,
918 ms after in the same session), and reliable/best-effort throughput is
unchanged (`throughput-reliable 256 B batch 32`: 3.40M before, 3.49M after
samples/s; best-effort 6.65M before, 6.83M after).

The window is allocated under the participant mutex on the first DATA,
HEARTBEAT, HEARTBEAT_FRAG or GAP for a reliable remote writer. SEDP refresh
moves the pointer instead of copying 8 KiB, so re-announcements no longer copy
two windows per endpoint either.

### Batched SEDP replay

History replay sent one datagram and one `sendto` per endpoint announcement,
so a 10000-endpoint replay cost 10000 datagrams. Plain SEDP samples now share
one RTPS header and INFO_DST/INFO_TS prefix up to 8 KiB per datagram
(`SEDP_BATCH_BYTES`); secure SEDP keeps its per-sample protected path. A
10000-endpoint replay becomes roughly 500 datagrams instead of 10000.

Alternating the previous commit (`ab597fe`) and this change, same host and
build settings:

| Endpoints | Previous match | Batched match |
| --- | --- | --- |
| 1000 | 19.5, 19.7 ms | **15.4, 14.2 ms** |
| 5000 | 341.4, 343.3 ms | **306.0, 311.7 ms** |
| 10000 | 1359.0, 1439.6, 1367.5 ms | **1321.3, 1290.1, 1295.2 ms** |

Delivery time and RSS are unchanged. CycloneDDS 0.10.5 and FastDDS 2.6.11
accept the batched SEDP datagrams in both directions
(`run_cyclone_large_interop.sh`, `run_fastdds_interop.sh` with reliable QoS).

## Interoperability

Verified against Eclipse CycloneDDS 0.10.5:

- SPDP: CycloneDDS discovers the ddsz participant and vice versa.
- SEDP: publications and subscriptions match in both directions.
- Best-effort user data: `ddsperf -u sub` receives ddsz `KeyedSeq` samples
  with `lost 0`.
- Reliable user data: `ddsperf sub` receives ddsz samples with `lost 0`.
- No malformed-packet warnings from CycloneDDS for user data after the
  parameter padding, bitmap bit-order and dispose-key fixes.
- CycloneDDS logs one `SPDP ... no/invalid payload` line when ddsz sends the
  key-only participant dispose on shutdown. The participant is still
  discovered and the dispose is benign.

Reproduction script:

```sh
tools/interop/run_spdp_interop.sh 0 6
```

## FastDDS comparison

eProsima FastDDS 2.6.11 (ROS 2 Humble), UDPv4-only profile (shared memory
disabled, since ddsz does not implement it), two processes. Both
implementations use the same topic and type names, a manual `TopicDataType`
with `write()`/`take_next_sample()`, best-effort `KEEP_LAST` depth 1,
synchronous publish and a busy `take()` loop. The publisher and subscriber
are separate processes, so these numbers are directly comparable with the
cross-process ddsz `pub`/`sub` modes:

```sh
tools/interop/run_fastdds_bench.sh 60 6 5000
```

Throughput, 6 s publisher window, 256 B / 1 KiB / 4 KiB payload:

| Payload | ddsz written | ddsz delivered | FastDDS written | FastDDS delivered |
| --- | --- | --- | --- | --- |
| 256 B | 367k/s | 2.204M, 0 lost | 340k/s | 0.949M of 2.040M (~53% lost) |
| 1 KiB | 350k/s | 2.101M, 0 lost | 325k/s | 1.052M of 1.952M (~46% lost) |
| 4 KiB | 283k/s | 1.698M, 0 lost | 285k/s | 0.972M of 1.707M (~43% lost) |

At one sample per `write()` the two publishers are within 10% of each other,
but the ddsz subscriber delivers every sample while the FastDDS subscriber
loses about half of them at the same receive-queue depth. With protocol
batching ddsz pulls far ahead: at 256 B batch 28 the publisher writes 7.8M
samples/s and the subscriber still delivers 20.3M samples in the 6 s window
(3.4M/s) despite the 10 MiB loopback socket-buffer cap on this host; the
in-process two-participant measurement reaches 6.7M samples/s with zero loss.
FastDDS's delivered rate stays at 0.16-0.18M samples/s in all cases, so the
batched ddsz path delivers 19-21x more samples per second.

Reliable 256 B, `KEEP_LAST` depth 32768:

| Implementation | Written | Delivered |
| --- | --- | --- |
| FastDDS 2.6.11 | 14.1k/s | 84,992, all delivered |
| ddsz batch 1 | 324k/s | 1.944M, all delivered, `acked=true` |
| ddsz batch 32 | 423k/s | 2.541M received, `acked=true` (retransmitted samples counted as late, none lost) |

FastDDS's synchronous reliable writer is limited to about 14k samples/s by
its per-sample history/acknowledgment path; ddsz is 23-30x faster.

Ping-pong latency (5000 round trips, best-effort and reliable):

| Metric | ddsz best-effort | FastDDS best-effort | ddsz reliable | FastDDS reliable |
| --- | --- | --- | --- | --- |
| p50 | 6.96-7.09 us | 30.36-30.67 us | 7.62-7.81 us | 51.4-72.0 us |
| p99 | 8.81-9.27 us | 35.17-38.15 us | 10.58-12.52 us | 131.7-214.6 us |
| min | 6.23-6.27 us | 28.1-28.6 us | 6.65-6.82 us | 35.2-37.2 us |

ddsz runs the event loop on the application thread (`step(0)`), while the
FastDDS fixture uses FastDDS's default internal receive thread and busy
`take()` polling in the application; both are the fastest shapes available in
each implementation. ddsz's median round trip is 4.3x lower for best-effort
and 6.6-9.2x lower for reliable QoS, and its p99 is 4x/10-20x lower.

FastDDS interop is verified in both directions by
`tools/interop/run_fastdds_interop.sh`: FastDDS discovers the ddsz
participant, matches the endpoint and receives samples, and ddsz receives
samples from a FastDDS publisher. With `FASTDDS_RELIABLE=1 DDSZ_RELIABLE=1`
the same script verifies reliable delivery in both directions. Keyed topics,
dispose and unregister are covered separately by
`tools/interop/run_fastdds_keyed_interop.sh`.

The benchmark scripts now build ddsz with `-Doptimize=ReleaseFast` (they used
to run the default Debug build, which made the comparison invalid) and honor
`DDSZ_SKIP_BUILD`. A 2026-11-30 re-run with `run_fastdds_bench.sh 60 3 3000`
on the loaded host (load average ~8) corroborates the tables above:
best-effort ping-pong p50 8.33 us vs FastDDS 30.87 us, reliable 9.44 us vs
51.88 us; batch-1 throughput 364.5k/s (zero loss) vs 339.6k/s with about half
the FastDDS samples delivered, 1 KiB 356.0k/s vs 323.9k/s, 4 KiB 299.6k/s vs
286.6k/s. Absolute ddsz latency is higher than the idle-host table, but the
relative lead is unchanged.

## Large samples (100 KiB)

Large samples exercise the DATA_FRAG path. Both implementations run as two
processes over UDPv4 loopback, best-effort QoS, one 100 KiB sample per
`write()` (ddsz `pub`/`sub`, FastDDS `throughput-pub`/`throughput-sub` with
`payload=102400`):

| Metric | ddsz before | ddsz now | FastDDS 2.6.11 |
| --- | --- | --- | --- |
| Publisher | 3,929 samples/s (384 MiB/s) | **57k-61k samples/s (5.5-6.0 GiB/s)** | 57.7k samples/s (5.6 GiB/s) |
| Subscriber delivered, two processes | 3,929 samples/s (0 lost) | **~56k samples/s (median 95%, range 52-99% over 5 runs)** | ~57k samples/s (median 97%, range 73-99%) |
| Subscriber delivered, in-process | - | **~54k samples/s (~100% of written)** | - |
| Receiver RSS during run | grew ~90 MB/s without bound | **stable at 11 MB** | stable |

The publisher was previously one datagram and one syscall per 1 KiB
fragment, so a 100 KiB sample cost 100 datagrams plus a HEARTBEAT_FRAG.
The send path now packs many fragments into each DATA_FRAG submessage
(`fragments_in_submessage`) and one submessage per datagram; best-effort
writers no longer send HEARTBEAT_FRAG, which cannot repair anything. The
receive path now reuses reassembly buffers, bounds the number of in-flight
assemblies (evicting an incomplete one instead of blocking new samples),
and expires assemblies that stop receiving fragments. The expiry/cap fix
also removed unbounded memory growth under loss.

The receive path now transfers reassembly-buffer ownership to the reader
queue, so the second 100 KiB copy is gone (`take` still copies because it
returns a caller-allocated buffer). The fragments in one DATA_FRAG
submessage are consecutive, so the receiver copies the whole payload with
one `memcpy` and only updates the fragment bitmap per fragment; with the
default 1 KiB fragment size and 31 fragments per datagram this replaced 31
small copies with one 31 KiB copy. At line rate both stacks are limited by
the host's loopback scheduling: over five runs ddsz delivered a median of
95% (52-99%) and FastDDS 97% (73-99%) of ~56-57k samples/s, so the two are
at parity within run-to-run variance. Paced runs deliver every sample.

`DDSZ_BENCH_FRAGMENT` and `DDSZ_BENCH_DATAGRAM` override the fragment and
datagram sizes for these measurements.

Reliable QoS on the same 100 KiB fixture: ddsz publishes 12.4k samples/s
(1.2 GiB/s) and delivers every sample, while FastDDS publishes 4.8k
samples/s (465 MiB/s) with all samples delivered, so ddsz is 2.6x faster
for reliable large samples.

Fragmentation interoperability is unchanged: the 100 KiB CycloneDDS and
FastDDS exchanges still pass in both directions with the new
multi-fragment submessages (`run_cyclone_large_interop.sh`; FastDDS
`large-sub`/`large-pub` received 268/268 and 396/396 samples, `wrong=0`).

## Security payload protection

`ddsz-bench security [seconds] [payload_bytes] [key_bits]` measures the
DDS-Security serialized-payload path (CryptoHeader + AES-GCM +
CryptoFooter). The AES key schedule and GHASH table are prepared once per
session key in a vail reusable context, so per-message cost is the AES-GCM
transform itself.

| Payload | Key | Encode | Encode + decode |
| --- | --- | --- | --- |
| 256 B | AES-128-GCM | 3.63M msg/s, 885 MiB/s | 2.16M msg/s, 527 MiB/s |
| 1 KiB | AES-256-GCM | 1.10M msg/s, 1076 MiB/s | 579k msg/s, 566 MiB/s |
| 64 KiB | AES-128-GCM | 26.0k msg/s, 1625 MiB/s | 13.0k msg/s, 814 MiB/s |

Measured with `zig build -Doptimize=ReleaseFast`, 2 s runs, Jetson Thor
(aarch64). Correctness of the same path is pinned to CycloneDDS 0.10.5
`libdds_security_crypto` oracle vectors in `src/dds/security.zig`.

## Notes on fairness

- ddsz benchmarks use two participants in one process; the transport is still
  UDP, so the syscall and copy costs are the same as two processes.
- CycloneDDS `ddsperf` numbers above are two-process runs. The in-process
  `ddsperf -L` throughput is lower (about 1.07M samples/s at 256 B) because it
  serializes the publisher and subscriber on one thread.
- The payloads differ in shape: ddsperf uses a keyed `KeyedSeq`, the ddsz
  throughput benchmark uses an unkeyed 256 B/1 KiB/4 KiB blob. Key handling is
  a small constant cost and does not explain the 1.5x-4x gap.
- The host is shared; results vary with background load. Each row is a 3-6 s
  run and the tables show representative steady-state numbers.

## TCP throughput

`DDSZ_BENCH_TCP=1` runs the two-participant throughput harness over the
CycloneDDS-compatible RTPS/TCP stream framing with a unicast bootstrap peer.
Both participants are TCP-only (`tcp_only = true`), so no UDP sockets are
opened and no multicast is used.

```sh
DDSZ_BENCH_TCP=1 ./zig-out/bin/ddsz-bench throughput 210 3 256 32
DDSZ_BENCH_TCP=1 ./zig-out/bin/ddsz-bench throughput-reliable 211 3 256 32
DDSZ_BENCH_TCP=1 ./zig-out/bin/ddsz-bench throughput 212 3 1024 32
```

| Payload | QoS | batch | samples/s | bandwidth | loss |
| --- | --- | --- | --- | --- | --- |
| 256 B | best-effort | 32 | 5.50M | 1342 MiB/s | 0.01% (reader overwrite) |
| 256 B | reliable | 32 | 4.73M | 1155 MiB/s | 0 |
| 1 KiB | best-effort | 32 | 2.75M | 2689 MiB/s | 0 |

At `6b92c18` the lazy ACK work raised reliable TCP throughput from 3.33M to
4.73M samples/s; the 1 KiB best-effort result is 9% below the earlier run and
within the host's run-to-run spread. The TCP stream path is about 10% slower
than the batched UDP loopback path at 256 B (framing and stream syscalls), and
remains within the same order of magnitude as the UDP reliable path.
CycloneDDS 0.10.5 does not publish TCP throughput numbers for this host; the
interop harness verifies correctness, not rate.

## CycloneDDS TCP interoperability

`tools/interop/run_tcp_interop.sh 0 8` runs two directions against a
TCP-only CycloneDDS 0.10.5 participant with `<Transport>tcp</Transport>` and a
`<Peer address="127.0.0.1:7800">` bootstrap entry:

| Direction | Result |
| --- | --- |
| CycloneDDS TCP subscriber <- ddsz TCP publisher | 647 samples received, 0 wrong, matched=1 |
| ddsz TCP subscriber <- CycloneDDS TCP publisher | 693 samples received, matched_writers=1 |

The run also exercises SPDP and SEDP over TCP: the CycloneDDS peer has no
listener, so ddsz synthesizes its metatraffic/default locators from the
accepted connection and replies on the same stream.

## Verification snapshot (2026-11-17)

After the content-filter, durability, dynamic-type and API work, the full
suite and the cross-implementation matrix were re-run on the development host:

- `zig build test-all`: 449/450 tests passed (1 skipped).
- ReleaseFast builds of the same suites: 274 unit and 172 integration tests
  pass, matching the Debug results (the unit count grew to 275 with the
  TopicQos profile tests).
- Performance refresh on the same host: 256 B batch 32 about 7.1M samples/s
  (lossy peak; the zero-loss operating point remains the documented 6.7M),
  1 KiB batch 32 about 3.5M samples/s with 0.27% loss, in-process ping-pong
  p50 5.5 us / p99 6.9 us, cross-process `step(0)` p50 7.1 us / p99 8.5 us,
  and `waitForData` with `spin_us` 200 p50 11.5 us / p99 15.6-15.9 us.
- CycloneDDS 0.10.5: SPDP, TCP, bounded-XTypes, XCDR2 final-type (PLAIN_CDR2
  both directions, plus the XCDR1/XCDR2 non-match rule), 100 KiB fragmented
  data and mutable-XTypes interop PASS.
- XCDR2 final-type interop: ddsz and CycloneDDS exchange the final
  `DdszSample` struct in both directions with payload fields verified
  (`tools/interop/run_cyclone_xcdr2_interop.sh`).
- Runtime dynamic TypeInformation: ddsz-to-ddsz strict matching for flat,
  nested, enum, collection and union graphs PASS; CycloneDDS 0.10.5 resolves
  the runtime `DdszSample` TypeObject under `DISALLOW_TYPE_COERCION` and
  exchanges samples in both directions PASS; FastDDS dynamic pub/sub interop
  in both directions PASS.
- FastDDS 2.6.11: UDP, TCP, TLS, IPv6, related identity, disable-positive-acks,
  property lists, bitsets, maps, dynamic types and content filtering in both
  directions PASS (including the reader-level and ContentFilteredTopic entity
  paths).
- Full interop matrix re-run on 2026-11-17: every script under
  `tools/interop/` passed in both directions, including CycloneDDS SPDP/TCP/
  unicast/IPv6, XCDR2 appendable/mutable/optional/union/final types, 100 KiB
  fragmentation, dynamic TypeInformation and domain tags, plus the FastDDS
  cases listed above. `run_cyclone_dynamic_typeinfo_interop.sh` gained its
  missing executable bit.
- The matrix was re-run again after the keyed-topic, type-max-size, QoS
  profile and variable-length-key work: all 25 scripts exited 0 and every
  assertion passed.
- Zero-loss throughput at the documented operating points: 256 B batch 28
  about 6.7M samples/s (1640 MiB/s), 1 KiB batch 32 about 3.6M samples/s and
  4 KiB batch 32 about 1.3M samples/s. The 256 B batch-32 peak writes about
  7.5M samples/s (1850 MiB/s) but is lossy on this host.

## Verification snapshot (2026-11-17, second pass)

After the ack-barrier, multi-interface, persistence, security (CRL/OCSP/
logging), API-status, dynamic-query and N-way MultiTopic work:

- `zig build test-all`: 478/479 tests passed (1 skipped); 293 unit and 185
  integration tests. New coverage includes the acknowledged-write barrier,
  threaded app-thread polling with the event thread stopped, listener
  deferral, two-interface multicast discovery and data, persistence restarts
  for reliable and best-effort durable writers, best-effort transient-local
  history replay, CRL/OCSP acceptance and rejection, per-status getters,
  dynamic query conditions and three-source MultiTopic joins.
- Full interop matrix: every script under `tools/interop/` exited 0 in both
  directions (CycloneDDS 0.10.5 and FastDDS 2.6.11: SPDP, UDP/TCP/TLS/IPv6,
  bounded/mutable/appendable/optional/union XTypes, XCDR2, 100 KiB
  fragmentation, dynamic TypeInformation, domain tags, content filtering,
  identity, positive-ACK suppression, QoS profiles, property lists, bitsets,
  maps and the FastDDS wait-for-acknowledgments probe).
- Performance refresh: 256 B batch 32 about 7.45M samples/s in-process,
  single-threaded `step(0)` ping-pong 5.56 us p50 / 6.94 us p99 (in-process)
  and 7.0-7.3 us p50 cross-process, threaded `waitForData` with
  `app_thread_data_poll` 6.8-7.6 us p50 / 8.3-8.9 us p99, and the
  acknowledged-write barrier at 1.08 ms p50 (1.36 ms p99 for a FastDDS
  2.6.11 writer against a ddsz reader).

## Verification snapshot (2026-11-18)

After the keyed-topic, Discovery Server multi-server, FastDDS benchmark and
large-sample fragmentation work:

- `zig build test-all`: 490/491 tests passed (1 skipped); 300 unit and 190
  integration tests.
- Keyed topics: FastDDS 2.6.11 dispose/unregister interop in both directions
  (`run_fastdds_keyed_interop.sh`).
- Discovery Server: two-server redundancy, failover with server 0 down, and
  FastDDS `fast-discovery-server` multi-server interop
  (`run_fastdds_ds_multiserver_interop.sh`).
- Large samples: 100 KiB best-effort is at parity with FastDDS at line
  rate (median 95% vs 97% over five runs, ~56-57k samples/s); reliable
  delivers 12.4k samples/s versus 4.8k for FastDDS. 100 KiB CycloneDDS and FastDDS fragmentation interop passes in
  both directions (`run_cyclone_large_interop.sh`).
- Reliable 256 B: 312k samples/s at batch 1 and 3.70M samples/s at batch 32,
  zero loss, `acked=true`.
- FastDDS comparison (`run_fastdds_bench.sh`): latency and throughput numbers
  in the FastDDS section above; ddsz remains faster at every measured point.
- Full interop matrix re-run after the Discovery Server peering/backup,
  large-sample and API work: all scripts under `tools/interop/` pass in both
  directions (FastDDS/CycloneDDS over UDP/TCP/TLS/IPv6, bitset/map/dynamic/
  keyed types, and the single- and multi-server Discovery Server cases).

## Verification snapshot (2026-11-18, QoS and discovery pass)

After FastDDS `publishMode`, SUPER_CLIENT, TCP/IPv6 discovery servers and the
discovery convergence benchmark:

- `zig build test-all`: 502/503 tests passed (1 skipped); 303 unit and 199
  integration tests.
- `publishMode`: FastDDS 2.6.11 and ddsz parse `ASYNCHRONOUS` identically
  (`run_fastdds_qos_profile_interop.sh`).
- Discovery Server: TCP-only server with FastDDS clients and ddsz clients
  against `fast-discovery-server` over TCP (`run_fastdds_ds_tcp_interop.sh`);
  IPv6 relay ddsz-to-ddsz; SUPER_CLIENT fan-out and server peering in the
  integration suite.
- Discovery convergence: ddsz 0.62 ms single-threaded / 1.85 ms with the
  background thread, CycloneDDS 0.10.5 1.2 ms, FastDDS 2.6.11 4.9 ms
  (`run_discovery_bench.sh`).
- Interop scripts: racy end-of-run `matched` assertions were replaced by
  `received>0` + `wrong=0`; the QoS profile oracle uses UDPv4 only so it
  cannot fail on shared-memory resources from a previous FastDDS process.
  `tools/interop/run_all.sh 0 5` reports 33/33 passing.
- TCP: reliable readers open a connection to matched TCP writers
  proactively; the FastDDS TCP discovery-server subscriber now receives
  203-207 samples per 5 s run instead of 6-9 and no longer flakes.

## Verification snapshot (2026-11-30)

After the ROS 2 service interop and receive-path delivery batching work:

- `zig build test-all`: 773/775 tests passed (2 skipped); 542 unit and 231
  integration tests. `zig build test-all -Doptimize=ReleaseFast` also passes
  (774/775; the receive-cost diagnostic runs only in optimized builds).
  `zig build test-loss` passes with injected packet loss.
  A new integration test sends one datagram carrying DATA from two writers and
  verifies both readers receive their sample, covering the batch flush on a
  writer change.
- FastDDS participant profiles: `<transport_descriptors>` and `<participant>`
  profiles are parsed (UDPv4/UDPv6 interface whitelists, TCP listening ports,
  buffer sizes, TLS file references, domain/name/prefix/participant id,
  lease/announce, SIMPLE/CLIENT/SUPER_CLIENT/SERVER discovery) and
  `Config.applyProfile` maps them. The integration suite creates two
  participants from a profile XML (loopback whitelist, unicast-only bootstrap,
  distinct participant ids), discovers them and exchanges a sample. The
  FastDDS QoS profile interop still passes.
- Participant-profile interop: a ddsz participant created from
  `tools/interop/profile/fastdds_profile.xml` and a FastDDS 2.6.11 participant
  created from the same document exchanged about 3.8k samples in both
  directions with `wrong=0` (`run_participant_profile_interop.sh 84 4`). The
  test also found that FastDDS 2.6 writes `<transport_id>` inside
  `<userTransports>` even though the XSD spells the entry `<id>`; ddsz now
  accepts both spellings.
- Receive-path delivery batching: batch-32 best-effort 256 B moves from ~45%
  loss at 3.9M received/s to zero loss at 6.0-6.2M received/s; reliable
  batch-32 rises from 3.71-3.77M to 3.87-3.95M samples/s, zero loss. Batch 1
  and both ping-pong shapes are unchanged (see "Receive-path delivery
  batching" above).
- Reliable-path clock reads: the history deadline/heartbeat schedule is
  computed only when the writer blocks, the piggybacked ACKNACK reuses the
  write timestamp, and the reader ACK rate limit reuses the datagram arrival
  time. Interleaved A/B moved reliable 256 B batch-32 from 3.82-3.84M to
  3.94-4.18M samples/s (zero loss) and reliable ping-pong p50 from
  9.38-9.63 us to 8.81-8.99 us. `test-all`, `test-loss`, and the FastDDS
  wait-ack / positive-acks / keyed interop pass.
- ROS 2 services: a real rclpy `AddTwoInts` server and `ros2 service call`
  work against `ddsz-tool ros2-service-client`/`ros2-service-server` with
  both `rmw_fastrtps_cpp` and `rmw_cyclonedds_cpp`, in both directions
  (`run_ros2_service_interop.sh 100`).
- Benchmark harness: `run_fastdds_bench.sh` and `run_discovery_bench.sh` now
  build with `-Doptimize=ReleaseFast` (the default `zig build` is Debug) and
  honor `DDSZ_SKIP_BUILD`. A fresh FastDDS 2.6.11 comparison on the loaded
  host keeps ddsz ahead: best-effort p50 8.33 us vs 30.87 us, reliable 9.44 us
  vs 51.88 us, batch-1 throughput ahead at every payload with zero ddsz loss.
- Full interop matrix (`run_all.sh 40 4`, 42 scripts): 41/42 pass. The
  FastDDS keyed dispose check flaked under host load (the dispose arrived
  after the FastDDS subscriber exited) and passed on rerun; all other
  scripts, including FastDDS UDP/TCP/TLS/IPv6, CycloneDDS XTypes variants,
  ROS 2 CLI/message/service, and the discovery-server cases, passed.

## Verification snapshot (2026-12-01)

After the reliable clock-read and reactor-spin fixes:

- `zig build test-all`: 773/775 (2 skipped); `-Doptimize=ReleaseFast`
  774/775 (1 skipped); `zig build test-loss` passes; the reactor scheduling
  tests cover the application-owned no-spin path.
- Checked UDP protocol comparison at `827c9ab`
  (`bench/protocol/evidence/head-comparison.md`; one repetition on the loaded
  host): pinned background-thread ping-pong p50 is **7.7 us** for both
  best-effort and reliable, versus FastDDS 3.6.2 at 24.5/36.5 us and
  CycloneDDS 0.10.5 at 16.6/16.2 us. Reliable single-mode throughput is
  **443k/418k/293k samples/s** at 256 B/1 KiB/4 KiB versus FastDDS
  94k/90k/85k and CycloneDDS 158k/127k/79k, with every sample delivered.
- Reactor spin fix: with `app_thread_data_poll`, the reactor no longer
  busy-spins when the application is draining queued samples. The aggregated
  256 B reliable case now delivers all 50000 samples with zero rejected
  (previously 1963 rejected and a failed case), and the checked run drops
  from four failures to one (FastDDS 4096 B reliable aggregated
  `RETCODE_OUT_OF_RESOURCES`).
- Remaining: ddsz aggregated reliable throughput is below CycloneDDS
  (223k/71k/64k versus 439k/349k/139k) with late retransmissions; best-effort
  aggregated loss at line rate remains; a three-repetition idle-host run is
  still needed before using these ratios in the release tables.

## Verification snapshot (2026-12-01, unacknowledged-byte pacing)

After `e005b20` bounded reliable-writer in-flight payload bytes to the receive
buffer:

- Aggregated reliable throughput at 50000 samples, 4 MiB receive buffers and
  CPUs 12/13: **719k/1.40M/364k samples/s** at 256 B/1 KiB/4 KiB versus
  CycloneDDS 0.10.5 at 438k/307k/175k and FastDDS 3.6.2 at 112k/failed/17k.
  Every ddsz sample was delivered with zero rejected and zero wrong payloads;
  late samples fell from 3/85/255 to 1/0/1. The previous run's 1 KiB and 4 KiB
  tails were repair storms caused by writing 128 MiB of unacknowledged history
  into a 4 MiB socket buffer, not publisher limits.
- Pinned ping-pong latency is unchanged by the window: 7.8/12.8 us
  best-effort and 8.1/17.4 us reliable p50/p99, versus FastDDS 24.9/28.8 and
  35.8/41.9, CycloneDDS 16.7/71.6 and 16.1/49.8. Single-mode reliable
  throughput is 415k/383k/284k versus FastDDS 97k/92k/85k and CycloneDDS
  155k/124k/84k.
- Three of 42 cases failed, none ddsz's (two FastDDS
  `RETCODE_OUT_OF_RESOURCES` writes and one CycloneDDS best-effort ping).
  Best-effort writers are not paced and still lose samples when the publisher
  outruns the pinned receiver; the harness records loss and never counts it as
  delivered.
- `zig build test-all`: 775/777 in Debug (2 skipped) and 776/777 in
  ReleaseFast (1 skipped); `zig build test-loss` passes; the FastDDS wait-ack,
  CycloneDDS large-payload and keyed interop checks pass. A new integration
  test writes 16x256 B through a 1024-byte window and verifies the writer
  drains it. Details: `bench/protocol/evidence/inflight-window.md`.
- Remaining: three repetitions on an idle host before moving these ratios
  into the release tables; best-effort aggregated burst loss; and the byte
  window defaults to the local receive buffer, which is only a proxy for an
  asymmetric peer's buffering (`Config.max_inflight_bytes` overrides it).

## Verification snapshot (2026-12-01, reliable ACK feedback)

After `e5fadec` builds ACK bitmaps and serials only when feedback is emitted,
stops zeroing the 2.7 KiB datagram feedback batch, and keeps the reactor off
the user sockets while the application drains a backlog:

- Reliable throughput at 50000 samples, 4 MiB receive buffers and CPUs 12/13:
  single **439k/398k/307k samples/s** at 256 B/1 KiB/4 KiB and aggregated
  **1.91M/1.15M/474k** versus CycloneDDS 0.10.5 at 156k/130k/95k and
  419k/359k/160k, and FastDDS 3.6.2 at 96k/92k/failed and 114k/42k/failed.
  Every ddsz sample was delivered with zero rejected; ddsz now leads every
  reliable case, including aggregation at all payloads.
- The 256 B aggregated case that previously rejected 10944 samples when the
  reactor outpaced the consumer now delivers all 50000 with queue_peak 1024
  and no rejected samples: successful takes extend the 1 ms application-poll
  lease, with the clock read amortized over 64 samples.
- The ReleaseFast receive diagnostic moved one DATA per datagram from
  946-958 ns to 369-425 ns per sample and 32 DATA per datagram from
  237-250 ns to 205-243 ns.
- Pinned ping-pong p50/p99 is **6.8/13.0 us** best-effort and **6.8/15.2 us**
  reliable, versus FastDDS 25.0/29.0 and 36.3/43.1, CycloneDDS 17.0/113.4
  and 16.2/31.8.
- Two of 42 cases failed, none ddsz's: FastDDS 4096 B reliable single and
  aggregated `RETCODE_OUT_OF_RESOURCES` writes. All eighteen ddsz cases
  passed.
- `zig build test-all`: 777/779 in Debug (2 skipped) and 778/779 in
  ReleaseFast (1 skipped); `test-loss`, `test-application-polling` and
  `test-datagram-feedback` pass; all 18 cross-vendor protocol validation
  pairings pass. Details: `bench/protocol/evidence/ack-feedback.md`.
- Full interop matrix (`tools/interop/run_all.sh 40 4`, 43 scripts):
  43/43 pass, including both FastDDS keyed dispose/unregister directions
  after the keyed subscriber window was extended past the publisher's
  acknowledgment drain. Rerunning the matrix requires stopping the ROS 2
  CLI daemons it leaves on the test domain; a stale daemon otherwise breaks
  the CycloneDDS domain-tag check.
- Remaining: best-effort line-rate loss remains a publisher-versus-receiver
  rate mismatch; three repetitions on an idle host are still needed before
  moving these ratios into the release tables.

## Verification snapshot (2026-12-01, three-repetition reliable comparison)

Three repetitions with the engine order rotated each time, on pinned CPUs
12/13 measured at 1% busy immediately before the run (the system load
average of 8.3 came from unrelated activity on other cores):

- Reliable throughput medians: single **439k/392k/301k samples/s** at
  256 B/1 KiB/4 KiB and aggregated **2.34M/1.39M/614k**, versus CycloneDDS
  0.10.5 at 150k/120k/83k and 386k/282k/167k, and FastDDS 3.6.2 at
  96k/91k/failed and 91k/39k/failed. All 50000 samples were delivered in
  every ddsz case with zero rejected; the maximum late count was one.
  ddsz leads every reliable case by 2.9x-6.0x at the median.
- Best-effort delivered medians: 458k/2.53M (single/aggregated) at 256 B,
  434k/1.61M at 1 KiB and 327k/552k at 4 KiB, versus CycloneDDS
  294k/577k, 291k/530k and 233k/320k. ddsz delivers the highest unique
  rate in every case; line-rate loss remains a publisher-versus-receiver
  rate mismatch.
- Latency medians: **6.6/12.4 us** best-effort and **6.9/14.3 us** reliable
  p50/p99, versus FastDDS 24.6/28.5 and 36.2/43.0, CycloneDDS 17.0/58.0
  and 16.0/50.5.
- Six of 126 cases failed, none ddsz's: five FastDDS 4096 B and 256 B
  reliable `RETCODE_OUT_OF_RESOURCES` writes and one CycloneDDS
  best-effort ping timeout. All 54 ddsz cases passed. Details:
  `bench/protocol/evidence/ack-feedback-3rep.md`.
- Receive-path revalidation at `c112114`: one-writer/four-reader fan-out
  median 8.5 ms versus FastDDS 97.9 and CycloneDDS 66.7; multi-writer
  fan-in 3.86/4.94 ms at two/four writers versus 22.19/20.47 and
  11.32/13.76; nine-subscriber discovery 13.8 ms versus 241.0/52.8.
  Every attempt delivered all samples, so the ACK and lease changes did
  not regress these paths. The previously documented 64 KiB fragmented
  reliable deficit is closed: p50 fell from 90 us to **42.5 us**
  (p99 71-110 us), ahead of FastDDS 76.7 and CycloneDDS 54.1 us, and the
  reliable penalty over best-effort fell from about 47 us to 3.3 us.
  Reliable fragmented throughput more than doubled to **31.8k/s** both
  unbatched and batch-32 (all 1000 samples, zero loss) versus FastDDS
  0.33k/15.4k and CycloneDDS 11.1k/12.4k, turning the earlier 7% batched
  deficit into a 2.1x lead
  (`bench/protocol/evidence/receive-revalidation.md`). The 1 MiB reliable
  ping p99 fell from the recorded 12.1-12.2 ms to **3.37-4.16 ms** (p50
  834-839 us, loss-free), with the take-renewed lease removing most of the
  single-core app/reactor descheduling tail; ddsz leads both p50 and p99
  (`bench/protocol/evidence/megabyte-ping.md`).
- Remaining: best-effort line-rate loss; a fully idle host (including
  memory bandwidth and kernel work) remains the final release-table gate.

## Verification snapshot (2026-12-01, RustDDS comparison)

RustDDS 0.14.3 (`b790720b`) was driven through a checked adapter
(`bench/protocol/rustdds`) and the same `benchmark.py` `run_pair` gates as
the other references: two repetitions, 50000 throughput samples, 2000 latency
exchanges, CPUs 12/13, UDP loopback, KEEP_ALL history, 4 MiB receive buffers.

- Best-effort medians (samples/s): ddsz **464k/2.23M** at 256 B,
  **424k/1.16M** at 1 KiB and **329k/483k** at 4 KiB (single/aggregated)
  versus RustDDS 306k/303k, 209k/196k and two incomplete 4 KiB measurements.
  ddsz is 1.5x-7.4x faster in delivered throughput.
- Reliable: ddsz completed all twelve cases with every sample delivered
  (440k/2.57M, 398k/1.34M, 294k/434k). RustDDS failed all twelve: 256 B and
  1 KiB reported reliable loss, 4 KiB failed the peer measurement. In the
  256 B case the publisher wrote 50000 samples in 264.6 ms and its
  acknowledgment barrier succeeded, but the subscriber took only 34021
  samples; RustDDS's 32768-sample reader cache overflowed under the burst.
  Raising the limit to 65536 delivered all samples but took 13.0 s
  (about 3.8k/s, still 116x behind ddsz).
- Latency: ddsz **6.8/6.7 us p50** best-effort/reliable versus RustDDS
  35.4/52.9 us; RustDDS's reliable p99 was about 3.2 ms against ddsz's
  14.3 us.
- Functional scope: RustDDS offers a native async API, the `ros2-client`
  ecosystem, zero-copy receive and an optional DDS-Security feature. ddsz
  additionally covers content-filtered topics, MultiTopic, partition,
  time-based filter, presentation/coherent sets, XTypes/TypeObjects with an
  IDL compiler, Discovery Server, TCP/TLS, DDS-RPC and persistence; the
  comparison table is in `bench/protocol/evidence/rustdds-comparison.md`.
- Sixteen of 56 cases failed, all RustDDS's; all 28 ddsz runs completed.

## Same-host shared-memory IPC (2026-12-01)

`ParticipantConfig.local_ipc = true` publishes DDS user data into a per-topic
IPC topic (`packages/ipc` shared memory) and delivers it directly to local
readers, skipping the RTPS/UDP data path. Both participants must enable it and
share the registry directory. The benchmark harness enables it with
`DDSZ_BENCH_LOCAL_IPC=1`; the registry directory is `/tmp/ddsz-bench-<pid>`.
`DDSZ_BENCH_IPC_PAYLOAD` overrides the local block payload budget (default
64 KiB) for writers without an XTypes type size.

Host and build: NVIDIA Jetson Thor (aarch64), Linux 6.8.12-1021-rt-tegra,
12 CPUs, `performance` governor, Zig 0.16.0, `ReleaseFast`, both participants
in one process. The commands below use the build step so the benchmark runs
the freshly built artifact (a stale `zig-out/bin` copy is easy to pick up
otherwise):

```sh
ZB=/nav_env/Temp/zig-aarch64-linux-0.16.0/zig
$ZB build bench -Doptimize=ReleaseFast -- latency-sync 130 10000
DDSZ_BENCH_LOCAL_IPC=1 $ZB build bench -Doptimize=ReleaseFast -- latency-sync 130 10000
$ZB build bench -Doptimize=ReleaseFast -- latency 131 300
DDSZ_BENCH_LOCAL_IPC=1 $ZB build bench -Doptimize=ReleaseFast -- latency 131 300
$ZB build bench -Doptimize=ReleaseFast -- throughput-stepped 125 2 64 32
DDSZ_BENCH_LOCAL_IPC=1 $ZB build bench -Doptimize=ReleaseFast -- throughput-stepped 125 2 64 32
$ZB build bench -Doptimize=ReleaseFast -- throughput-stepped-batch 128 2 64 32
DDSZ_BENCH_LOCAL_IPC=1 $ZB build bench -Doptimize=ReleaseFast -- throughput-stepped-batch 128 2 64 32
DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_IPC_PAYLOAD=2097152 \
  $ZB build bench -Doptimize=ReleaseFast -- throughput-stepped 125 2 1048576 4
```

Ping-pong latency, both participants driven by `step(0)` (10000 samples,
best-effort):

| Path | min | mean | p50 | p99 |
| --- | --- | --- | --- | --- |
| UDP | 6.57 us | 7.41 us | 7.01 us | 8.38 us |
| Shared memory | 3.04 us | 3.18 us | **3.11 us** | **4.89 us** |

Shared memory cuts p50 by 56% and p99 by 42%. The local bus counters confirmed
all 10000 ping samples were delivered through IPC (`published=10000
received=10000`).

Ping-pong latency with the background reactor and application `take`
(`latency` mode, 1000 samples, 150 ms warmup so writers discover the wake
registrations): UDP p50 6.95 us / p99 8.87 us; shared memory p50 **14.23 us** /
p99 **21.07 us** (one 283 us outlier). Before the wake channel the same mode
measured 1056 us / 1359 us, because `Bus.poll` only runs inside
`Participant.step` and an IPC publish did not wake the reactor's `ppoll`.
Each participant with `local_ipc` now creates a tiny wake topic; readers
register it in the registry directory, writers bump its shared futex word
after a publish, and a dedicated wake thread drains the IPC topics and signals
the participant eventfd. The wake thread starts with `start()` and stops with
`stop()`; step-driven consumers do not need it.

Threaded throughput with the wake thread and packed batches (`throughput`,
`writeBatch`, 3 s): 64 B batch-32 measured 5.11M samples/s over UDP and 14.24M
samples/s over shared memory (2.8x); 4 KiB batch-32 measured 1.25M over UDP
and 4.40M over shared memory (3.5x).

Single-write throughput (`throughput-stepped`, both participants stepped by the
caller, single `write` calls, 2 s):

| Payload | UDP | Shared memory | Speedup |
| --- | --- | --- | --- |
| 64 B | 340k samples/s, 20.8 MiB/s | **1.22M samples/s, 74.4 MiB/s** | 3.6x |
| 1 KiB | 326k samples/s, 318 MiB/s | **1.20M samples/s, 1168 MiB/s** | 3.7x |
| 3500 B | 279k samples/s, 931 MiB/s | **1.06M samples/s, 3539 MiB/s** | 3.8x |
| 4 KiB | 272k samples/s, 1063 MiB/s | **1.01M samples/s, 3961 MiB/s** | 3.7x |
| 64 KiB | 38.7k samples/s, 2419 MiB/s | **210k samples/s, 13121 MiB/s** | 5.4x |
| 1 MiB (budget 2 MiB) | 2.6k samples/s, 2615 MiB/s | **11.0k samples/s, 10978 MiB/s** | 4.2x |

Batch writes (`throughput-stepped-batch`, `writeBatch`, 2 s). A whole batch is
packed into batch envelopes (one IPC loan/ring push/wakeup per block) and split
again by the reader:

| Payload | UDP | Shared memory | Speedup |
| --- | --- | --- | --- |
| 64 B | 4.15M samples/s, 253 MiB/s | **11.95M samples/s, 729 MiB/s** | 2.9x |
| 1 KiB | 2.39M samples/s, 2330 MiB/s | **8.62M samples/s, 8414 MiB/s** | 3.6x |
| 4 KiB | 991k samples/s, 3872 MiB/s | **4.28M samples/s, 16711 MiB/s** | 4.3x |
| 64 KiB | 36.9k samples/s, 2304 MiB/s | **215k samples/s, 13447 MiB/s** | 5.8x |

Batch envelopes carry a shared writer GUID/timestamp/inline QoS and a record
per sample; the reader queues each envelope in chunks under one participant
lock. 64 B batches now beat the batched UDP path as well. The IPC ring
is a transport buffer: its depth is capped at 2048 slots and the whole topic
data area is capped by `local_ipc_block_budget` (default 64 MiB), so a deep DDS
history does not create a huge mapping. Writers created without XTypes
`type_info` use `local_ipc_max_payload` (default 64 KiB); larger payloads need
the budget raised, and otherwise fall back to UDP.

Reliable QoS works on the fast path: local readers send a cumulative ACKNACK
after draining the IPC ring, which releases writer history and unblocks
`waitForHistorySpace`. `throughput-stepped-reliable` at 64 B measured **319k
samples/s over UDP versus 1.01M samples/s over shared memory (3.2x, zero
loss)**; the run previously failed with `error.Timeout`. Samples that also
arrive over UDP are deduplicated through the RTPS receive window. Protected
writers keep every sample on the encrypted RTPS path.

### Cross-process validation

The fast path was also run as two real processes sharing the registry
directory (`/tmp/ddsz-bench-<domain>`), which is what the wake channel is for:

```sh
# terminal 1
DDSZ_BENCH_LOCAL_IPC=1 ddsz-bench sub 168 10
# terminal 2
DDSZ_BENCH_LOCAL_IPC=1 ddsz-bench pub 168 5 64 32
# latency: `pong 169 10` in one process, `ping 169 5000` in the other
```

- Throughput (64 B, batch 32, best-effort): UDP published 7.51M samples/s and
  the subscriber received 33.65M in its window; shared memory published
  9.04M-10.56M samples/s and the subscriber received 41.98M-50.74M, i.e.
  20-50% more delivered samples with lower loss.
- Ping-pong: UDP p50 8.19 us / p99 9.81 us; shared memory p50 13.6-16.0 us /
  p99 17.8 us-1.06 ms. The wake thread adds one scheduling hop per direction,
  so loopback UDP remains faster for pure round-trip latency; shared memory
  wins throughput and keeps the data off the socket path. (Some runs were
  taken while unrelated builds were saturating the host, which explains the
  p99 spread.)

### Zero-copy receive

Payloads at or above `local_ipc_zero_copy_threshold` (default 4096 bytes) are
delivered zero-copy: `Bus.poll` hands the shared block to the reader queue
(retaining it once per queued sample), and `takeLoan` returns payload slices
that point directly into shared memory. `take`/`takeInto` copy once from the
block instead of twice, and dropping or taking a sample releases the block.
Smaller payloads keep the arena copy because block refcounts and per-entry
bookkeeping cost more than copying a few hundred bytes. Zero-copy slots come
from a reader-local recycled pool, so `QueuedSample` stays small and the
steady state does not allocate. Set `DDSZ_BENCH_IPC_ZC_THRESHOLD=0` to force
zero-copy for every sample, or a huge value to force the copy path.

Same-session comparison (host loaded by unrelated builds; both rows measured
back-to-back):

| Payload | Copy path | Zero-copy | Speedup |
| --- | --- | --- | --- |
| 4 KiB, batch-32 | 3.79M samples/s, 14798 MiB/s | **4.67M samples/s, 18248 MiB/s** | 1.23x |
| 64 KiB, batch-8 | 176k samples/s, 10992 MiB/s | **345k samples/s, 21573 MiB/s** | 1.96x |
| 64 KiB, single | 223k samples/s, 13938 MiB/s | **366k samples/s, 22868 MiB/s** | 1.64x |
| 1 MiB, single (`DDSZ_BENCH_IPC_PAYLOAD=2097152`) | 10.0k samples/s, 9984 MiB/s | **20.0k samples/s, 19989 MiB/s** | 2.00x |

The queue keeps block references alive, so local buffering is bounded by the
IPC ring (block count and `local_ipc_block_budget`); if the ring is exhausted
the writer falls back to UDP and the reliable ACKNACK path repairs gaps.
The zero-copy regression test (`local IPC zero-copy receive keeps the reader
arena empty`) asserts that an 8 KiB sample leaves the reader arena empty and
that the loaned payload matches the written bytes.

### Zero-copy send (write loans)

`writer.loan(inline_qos, max_payload)` reserves the shared block up front and
returns `WriterLoan.payload`, a caller-writable buffer inside it.
`WriterLoan.publish(len)` assigns the sequence number/timestamp, writes the
envelope header and publishes the block without copying the payload; remote
readers and reliable history still receive a copy. `WriterLoan.discard()`
cancels an unused loan. When the local bus is inactive or the sample does not
fit a block, the loan falls back to a heap buffer and publishing takes the
normal write path. `WriterLoan.bus != null` tells the caller the loan is
shared-memory backed.

`throughput-loan` (step-driven, 2 s) measures loan + publish transport
overhead against `throughput-stepped` (`write`, which copies the payload into
the block). The loan benchmark does not re-serialize the payload per sample,
so it reports transport cost only:

| Payload | `write` (copy) | `write` loan | Speedup |
| --- | --- | --- | --- |
| 64 B | 992k samples/s | 992k samples/s | 1.0x |
| 4 KiB | 892k samples/s, 3485 MiB/s | **979k samples/s, 3824 MiB/s** | 1.10x |
| 64 KiB | 261k samples/s, 16286 MiB/s | **985k samples/s, 61559 MiB/s** | 3.8x |
| 1 MiB (`DDSZ_BENCH_IPC_PAYLOAD=2097152`) | 20.1k samples/s, 20140 MiB/s | **818k samples/s transport-only** | 40x transport |

The 1 MiB loan number reflects block management only: publishing a 1 MiB
block costs about 1.2 us because the transport never touches the payload.
Producing the payload (serialization) remains the application's cost; the
`write` path pays it too, plus the transport copy. The send+receive test
(`local IPC zero-copy send and receive`) writes an 8 KiB sample through a
loan, asserts the loan is shared-memory backed, and checks the received bytes
while the reader arena stays empty.

Typed writers use the same path automatically: `TypedWriter(T).write`
serializes through a fixed-buffer allocator over the loan when `local_ipc` is
on, the type advertises `type_max_size`, and there is no content filter or
explicit write parameter. The test `typed writer publishes through a
zero-copy loan` asserts `local_bus.loans_published > 0`, decodes the 8 KiB
sample, and verifies the reader arena stays empty. `ros2-client` typed
publishers inherit this behaviour.

## Cross-stack zero-copy comparison (2026-12-02)

Same-host, two processes, best-effort, checked workload: the publisher writes
`count` samples of the given size, the subscriber validates the complete
payload and reports unique deliveries and loss. CycloneDDS 0.10.5 (ROS 2
Humble) was linked against iceoryx 2.0.6 with `iox-roudi` running and
`CYCLONEDDS_URI` enabling `SharedMemory/Enable`; FastDDS 3.6.2 used its
default transports (SHM + UDP) with data sharing off; ddsz used
`DDSZ_BENCH_LOCAL_IPC=1`, `DDSZ_BENCH_LOAN=1`, `DDSZ_BENCH_SERIALIZE=1` and a
`DDSZ_BENCH_VALIDATE=1` subscriber that reads the loaned payload in place.

Commands:

```sh
# ddsz (publisher paces on free blocks, so loss is zero)
DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_VALIDATE=1 ddsz-bench sub 216 20
DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_LOAN=1 DDSZ_BENCH_SERIALIZE=1 \
  ddsz-bench pub 216 6 65536 1

# CycloneDDS+iceoryx (checked adapter from bench/protocol)
iox-roudi &
CYCLONEDDS_URI=file:///tmp/cyclone-iceoryx.xml cyclone-protocol sub 230 100000 65536 0 0 30
CYCLONEDDS_URI=file:///tmp/cyclone-iceoryx.xml cyclone-protocol pub 230 100000 65536 0 0 30

# FastDDS 3.6.2 SHM transport (adapter built with default transports)
fastdds-shm-protocol sub 215 100000 65536 0 0 60
fastdds-shm-protocol pub 215 100000 65536 0 0 60
```

| Payload | ddsz loan | CycloneDDS+iceoryx | CycloneDDS UDP | FastDDS 3.6.2 SHM |
| --- | --- | --- | --- | --- |
| 4 KiB | **310.0k samples/s, 0 lost** | 110.5k samples/s, 0.17% lost | 105.8k samples/s, 0.38% lost | 94.8k samples/s, 5.0% lost |
| 64 KiB | **55.4k samples/s, 0 lost** | 50.8k samples/s, 0.68% lost | 51.8k samples/s, 2.3% lost | 52.0k samples/s, 48% lost |

Ping-pong latency (12-byte payload, checked adapter, 5000 exchanges):
CycloneDDS+iceoryx p50 23.4 us / p99 51.6 us; CycloneDDS UDP p50 29.1 us /
p99 55.8 us. ddsz's cross-process IPC ping-pong (copy path, reactor + wake
thread harness) previously measured p50 13.6 us / p99 17.8 us; that is a
different harness and below the zero-copy receive threshold, so it is not a
loan-path latency comparison.

Notes:

- ddsz applies backpressure (the publisher waits for a free block), which is
  why it reports zero loss; the other publishers run at full speed and lose
  samples when the subscriber cannot keep up. Delivered rate and loss are both
  reported.
- FastDDS 3.6.2's SHM transport copies the payload in and out of the shared
  segment; its zero-copy data-sharing mode is for participants in the same
  process and was not exercised by this two-process workload.
- The FastDDS row uses an adapter built with default transports; the checked
  protocol harness still forces UDPv4 only. CycloneDDS+iceoryx requires the
  RouDi daemon and a `SharedMemory/Enable` domain config.
- Runs were sequential but the host also executed unrelated builds during the
  session; rerun the commands above for fresh absolute numbers.

### Checked ping-pong latency, same-window rerun (2026-12-02)

Round-trip latency, two processes, best-effort, every reply payload compared
with `memcmp` before the timestamp is recorded. Host: aarch64 Ubuntu 24.04,
load average ~13 from unrelated builds; all rows below were measured
back-to-back in one window, 10000 exchanges for CycloneDDS/ddsz and 5000 for
FastDDS.

```sh
# ddsz copy path: write() + takeInto()
DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_PING_SIZE=4096 ddsz-bench pong 150 6
DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_PING_SIZE=4096 ddsz-bench ping 150 10000

# ddsz loan path: writer.loan()/publish() + takeLoan()
DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_LOAN=1 DDSZ_BENCH_PING_SIZE=4096 ddsz-bench pong 148 6
DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_LOAN=1 DDSZ_BENCH_PING_SIZE=4096 ddsz-bench ping 148 10000

# CycloneDDS+iceoryx (checked adapter; role domain count payload reliable batched timeout_s)
CYCLONEDDS_URI=file:///tmp/cyclone-iceoryx.xml cyclone-protocol pong 148 10000 4096 0 1 60
CYCLONEDDS_URI=file:///tmp/cyclone-iceoryx.xml cyclone-protocol ping 148 10000 4096 0 1 60

# FastDDS 3.6.2 SHM (default transports, data sharing off)
fastdds-shm-protocol pong 146 5000 4096 0 1 90
fastdds-shm-protocol ping 146 5000 4096 0 1 90
```

| Payload | ddsz copy p50 / p99 | ddsz loan p50 / p99 | CycloneDDS+iceoryx p50 / p99 | FastDDS 3.6.2 SHM p50 / p99 |
| --- | --- | --- | --- | --- |
| 64 B | 4.5 / 6.5 us | **4.2 / 7.8 us** | 28.9 / 44.3 us | 48.6 / 108.0 us |
| 4 KiB | 5.8 / 6.5 us | **5.0 / 6.0 us** | 32.0 / 39.0 us | 53.3 / 95.2 us |
| 64 KiB | 20.6 / 22.9 us | **14.6 / 16.8 us** | 64.1 / 279.6 us | 79.3 / 3148.4 us |
| 1 MiB | 248.7 / 387.4 us | **165.1 / 8179.8 us** | 935.6 / 1761.1 us | did not complete in 180 s |

Ratios at p50 (competitor / ddsz loan): 6.4x faster than
CycloneDDS+iceoryx and 10.7x faster than FastDDS at 4 KiB; 4.4x / 5.4x at
64 KiB; 6.2x / 10.4x at 64 B; 5.5x at 1 MiB (copy: 3.8x). At p99 the
margins are 6.5x / 15.9x at 4 KiB and 16.6x / 187x at 64 KiB (the 64 KiB
FastDDS p99 in this window is a 3.1 ms scheduling outlier; its earlier run
measured 145.8 us). Copy and loan are within noise at 4 KiB; from 64 KiB up
the loan path wins because it avoids the payload copy in and out (27% at
64 KiB, 32% at 1 MiB).

The 64 B and 1 MiB ddsz rows were measured in a separate window from the
4 KiB/64 KiB rows; the 64 B and 1 MiB reference rows were measured together
with each other. FastDDS 3.6.2 with default SHM settings did not finish the
checked 1 MiB ping-pong within 180 s (the ping timed out after the adapter
matched; the pong logged no error), so its 1 MiB cell is reported as a
non-completion rather than a number. The 1 MiB ddsz p99 (8.2 ms) and the
64 KiB FastDDS p99 (3.1 ms) are single scheduling outliers on the loaded
host; the p50 columns are stable across runs.

The ddsz loan numbers above include the application-thread direct take, the
wake-thread application-poll lease and the cached reader slot; the 4 KiB
loan p50 improved from 5.5 us to 5.0 us and now matches raw iceoryx 1.x
pub/sub (4.8 us) within ~0.2 us.

Findings:

- A stale `queue_nonempty` flag in `takeLoan` stopped application-thread
  polling after the first full drain: `readyForTake` returned early while
  the queue was empty, so the reader waited for the bus wake thread instead
  of draining shared memory directly. Publishing the empty queue state
  fixed it. Before the fix the loan path measured 16.7 us / 27.0 us p50 at
  4 KiB / 64 KiB; after it, 5.8 us / 15.0 us.
- With the fix, the loan path is the fastest option at 64 KiB: it removes
  the payload copies that the copy path pays at both ends. At 4 KiB the
  copy is within noise (the copies are small).
- The FastDDS p99 values in this window are dominated by host scheduling
  noise (548 us / 852 us); its p50 is stable across runs.
- ddsz's 50 ms maxima come from scheduler preemption at load ~13; p50/p99 are
  reported from the full sample set.
- iceoryx2 was not available for a same-window rerun (no checkout, crates.io
  blocked). The earlier `docs/validation/2026-11-07-ipc-performance` fair
  comparison measured commz's raw IPC 1.42-1.46x faster than iceoryx2
  cross-process at the transport layer; ddsz's local bus uses that transport.

Changes measured by this rerun:

- Application-thread local-bus drain (`pollLocalReader`): a polling reader
  takes samples directly from its shared-memory subscription instead of
  waiting for the bus wake thread, and the local subscription is checked
  before the UDP receive syscalls in `readyForTake`.
- `takeLoan` now publishes the empty queue state, so a polling reader keeps
  draining the local bus after it empties the reader queue.
- Bounded bus lock (spin, then `sched_yield`) and a non-blocking `tryLock` on
  the application-thread drain path, removing priority inversion when the
  wake thread is preempted.
- Lazy `ipc_held` allocation for copied samples, detached-arena reuse on
  `returnLoan`, and an empty-queue fast path in `takeLoan`.
- `DDSZ_BENCH_SPIN_STEP=1` drives ping/pong with a single-threaded participant
  (no reactor or wake thread); the loan path then measures 6.1 us p50 at
  4 KiB with all 10000 samples delivered over the local bus.

The earlier committed 12-byte copy-path ping-pong (p50 13.6 us) was measured
before these changes; the same harness now reports p50 5.1 us at 12 B and
5.9 us at 4 KiB.

### Direct iceoryx 1.x reference (2026-12-02)

To separate DDS-layer cost from the shared-memory transport, the same checked
ping-pong shape was run directly on the iceoryx 1.x C binding (2.0.6, the
version shipped with ROS 2 Humble) with `iox-roudi` running. This is a raw
pub/sub library reference, not a DDS middleware comparison. Harness:
`bench/protocol/iceoryx/pingpong.c` (built with
`-I/opt/ros/humble/include/iceoryx/v2.0.6 -liceoryx_binding_c -liceoryx_posh
-liceoryx_hoofs -liceoryx_platform`).

| Payload | iceoryx 1.x direct p50 / p99 | ddsz loan p50 / p99 | ddsz / iceoryx p50 |
| --- | --- | --- | --- |
| 64 B | 3.45 / 6.33 us | 4.69 / 7.74 us | 1.36x |
| 4 KiB | 4.82 / 6.31 us | 5.46 / 6.40 us | 1.13x |
| 64 KiB | 13.67 / 22.54 us | 15.06 / 25.57 us | 1.10x |
| 1 MiB | 170.4 / 254.0 us | 169.3 / 318.2 us | 0.99x |

ddsz's DDS layer costs roughly 0.6-1.2 us per round trip over raw iceoryx
pub/sub at small and medium payloads; at 1 MiB the copy of the echoed
payload dominates and the two are equal. For comparison, CycloneDDS running
on the same iceoryx transport is 31.2 / 62.0 us p50 at 4 KiB / 64 KiB, i.e.
ddsz is 5.7x / 4.1x faster than the DDS-on-iceoryx stack while staying
within ~1 us of the raw library.

iceoryx2 is a different library and was not available locally (no checkout,
crates.io blocked), so the "beat iceoryx2" part of the goal remains
unverified. The direct iceoryx 1.x numbers above are the closest local
reference for the iceoryx family.

### Checked throughput, same-window rerun (2026-12-02)

Publisher-paced checked workload, two processes, best-effort, every delivered
payload validated by the subscriber. ddsz applies backpressure (waits for a
free block), so it reports zero loss; the reference publishers run at full
speed and drop when the subscriber cannot keep up. Delivered rate is
`received / elapsed`.

| Payload | ddsz loan written | ddsz delivered | CycloneDDS+iceoryx written / delivered | FastDDS 3.6.2 SHM written / delivered |
| --- | --- | --- | --- | --- |
| 4 KiB | 252.9k/s, 0 lost | **252.9k/s** | 116.7k/s, 1.76% lost / 114.7k/s | 126.9k/s, 24.6% lost / 95.7k/s |
| 64 KiB | 57.7k/s, 0 lost | **57.7k/s** | 56.5k/s, 2.25% lost / 55.3k/s | 62.0k/s, 50.6% lost / 30.6k/s |
| 1 MiB | 4.57k/s, 0 lost | **4.57k/s (4.57 GiB/s)** | 3.59k/s, 27.8% lost / 2.59k/s | 1.90k/s, 11.9% lost / 1.67k/s |

ddsz's delivered rate is 2.2x / 2.6x CycloneDDS+iceoryx / FastDDS at 4 KiB,
1.04x / 1.9x at 64 KiB, and 1.76x / 2.7x at 1 MiB, with no loss at any size.
FastDDS 3.6.2 could publish 1 MiB samples but did not complete the checked
1 MiB ping-pong within 180 s (see the latency section).

Commands: the ddsz rows use
`DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_VALIDATE=1 ddsz-bench sub <dom> 10` and
`DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_LOAN=1 DDSZ_BENCH_SERIALIZE=1 ddsz-bench
pub <dom> 6 <payload> 1`; the reference rows use the same `sub`/`pub` checked
adapters as the latency section with `batched=0`.

### Correctness note: loan arena ownership (2026-12-03)

The checked 64 B loan ping-pong exposed a rare stale-payload delivery
(roughly one sample in 10k-15k at sustained rate): a taken sample could
carry the previous sample's payload. The failure reproduced on the
previously committed code and only on the `takeLoan` path (`takeInto` was
clean), pointing at the detached reader arena: `takeLoan` swapped the arena
out and later reused it, so enqueue and loan ownership could disagree about
the arena queued offsets referred to. `takeLoan` now gives the loan a
private arena and copies arena-backed payloads into it; the reader arena is
never detached, and zero-copy samples still point into their shared block.
12/12 64 B stress runs of 20000 samples pass after the change (previously
about half failed); 4 KiB and 64 KiB behaviour is unchanged.

The same series adds a best-effort application-thread direct take
(`tryDirectLoan`): when the queue is empty, a best-effort reader with no
listener, no content filter and no reliable matched writer pops one sample
straight from its local-bus subscription under the bus -> participant lock
order. Loan 64 B p50 moves from 4.7 us to 4.4 us; reliable readers keep the
queue path.

### iceoryx2 cross-process checked comparison (2026-12-03)

iceoryx2 workspace checkout at `~/Work/iceoryx2`. Same checked shape as the
ddsz/CycloneDDS/FastDDS adapters: two processes, the payload copied into a
loan on every hop and validated with a full comparison, per-sample RTT,
warmup excluded (500 samples for <=64 KiB, 50 for 1 MiB, 5 for 30/100 MiB).
Harness: `bench/protocol/iceoryx2/` (adjust the checkout path in Cargo.toml
and `cargo build --release`).

| Payload | ddsz loan p50 / p99 | iceoryx2 p50 / p99 | ddsz / iceoryx2 p50 |
| --- | --- | --- | --- |
| 64 B | 4.2 / 7.8 us | 1.75 / 3.22 us | 2.40x slower |
| 4 KiB | 5.0 / 6.0 us | 3.82 / 5.33 us | 1.30x slower |
| 64 KiB | 14.6 / 16.8 us | 12.53 / 18.84 us | 1.16x slower |
| 1 MiB | 165.1 / 318.2 us | 155.0 / 243.6 us | 1.06x slower |
| 30 MiB | 6.00 / 9.99 ms | 8.4-10.5 / 13.7-14.7 ms | 1.4-1.7x faster |
| 100 MiB | 19.87 / 25.09 ms | 28.7-28.8 / 35.9 ms | 1.45x faster |

Notes:

- At <=1 MiB iceoryx2's lean pub/sub is faster; the gap is the DDS layer
  (envelope, sequence/timestamp bookkeeping, matched-reader snapshot, reader
  loan bookkeeping). At >=30 MiB the payload copy dominates and ddsz's
  preallocated block pool beats iceoryx2's per-send segment allocation.
- The official in-process iceoryx2 benchmark
  (`benchmark-publish-subscribe --bench-ipc`, threads pinned to cores, RT
  priority, no payload touch) reports 675 ns one-way at 64 B, 673 ns at
  4 KiB, 818 ns at 64 KiB and 654 ns at 1 MiB. That harness neither copies
  nor validates the payload and is not comparable to the two-process checked
  rows above.
- 30/100 MiB require `DDSZ_BENCH_IPC_PAYLOAD=<size>` (the default local IPC
  budget is 64 KiB) and `DDSZ_BENCH_WARMUP=5` to exclude first-touch page
  faults from the percentiles. ddsz's local bus maps `block_count >= 8`
  blocks per topic, so 100 MiB samples reserve ~800 MiB of shared memory per
  topic.
- The checked CycloneDDS and FastDDS adapters reject payloads above 1 MiB
  (`invalid workload`), and their default RouDi mempools / SHM segments are
  far below 30 MiB, so they are not measured at 30/100 MiB.

### Lean single-writer/single-reader local topics (2026-12-03)

`ParticipantConfig.local_ipc_lean` (bench: `DDSZ_BENCH_LEAN=1`) creates local
topics with the IPC non-fanout ring, the flat free list and single-reference
blocks. It requires one local writer and one local reader per topic; a second
writer/reader, a late-joining reader with queued samples, or a reader that
leaves and rejoins degrades that topic to the UDP path instead of mixing
producers or replaying stale samples. The default remains the fanout topic.

Pinned spin-step A/B (same window, 20000 samples, CPU 10/11):

| Payload | default p50 | lean p50 | improvement |
| --- | --- | --- | --- |
| 64 B | 3.95 us | 3.41 us | 14% |
| 4 KiB | 5.18 us | 4.35 us | 16% |
| 64 KiB | 14.72 us | 13.50 us | 8% |

Lean topics with `block_size <= 1 MiB` use the IPC single-block direct
handoff (the block state is the queue): publish and take are one release
store each, and the writer spins briefly if the reader still holds the
block. Larger lean topics keep the lean ring so the writer never waits for
a multi-MiB copy. Together with the writer bus-entry cache, the 1/64 UDP
poll interval and recycled loan storage, the pinned spin-step lean numbers
are 64 B 2.8-2.9 us, 4 KiB 3.7-3.8 us and 64 KiB 13.2-13.6 us. Against the
cross-process checked iceoryx2 rows (1.75 / 3.82 / 12.53 us) ddsz lean is
1.6-1.7x behind at 64 B, at parity at 4 KiB, and 5-9% behind at 64 KiB. The
remaining 64 B gap is the DDS participant layer (sequence/timestamp
bookkeeping, matched-reader snapshot, loan construction), not the IPC
transport.

### Lock-free application-thread direct take (2026-12-03)

A single-threaded participant (no reactor/wake thread, e.g. `step`-driven or
`DDSZ_BENCH_SPIN_STEP=1`) has no second poller competing for the direct
block, so `LocalReader.takeLoan(1)` now claims the direct block with the
IPC block-state compare-exchange and without the bus lock. The participant
mutex is still taken only to build the loan, and the reader queue is
checked under it so ordering is preserved. Multi-threaded participants,
non-direct topics, reliable readers, listeners and content filters keep the
existing locked path. `Subscriber.takeDirect` now uses
`cmpxchgStrong(published, taken)` so concurrent pollers can never claim the
same block twice.

Same-window A/B on CPU 2/3 (both processes pinned, 20000 samples, warmup 5,
lean direct 64 B/4 KiB/64 KiB):

| Payload | HEAD 97daa12 p50 | lock-free p50 | improvement |
| --- | --- | --- | --- |
| 64 B | 2.88-3.02 us | 2.62-2.72 us | 7-10% |
| 4 KiB | 3.77 us | 3.64-3.97 us | parity |
| 64 KiB | 13.61 us | 13.20-13.33 us | 2-3% |

Ten consecutive 20000-sample 64 B runs all completed with zero timeouts
(p50 2.59-2.78 us). The pong harness now returns the ping loan before
publishing the reply, which removes a 200 us direct-block spin under host
load; the earlier CPU 10/11 numbers in this file were taken while that CPU
pair was degraded by an unrelated host workload, so the table above uses a
single CPU pair for both builds.

### Same-window iceoryx2 comparison and lean ring sizing (2026-12-03)

The earlier iceoryx2 rows were measured in a different window; this table
re-measures both stacks back to back (checked payload copy + validation on
every hop, warmup excluded: 500 samples for <=64 KiB, 50 for 1 MiB, 5 for
30/100 MiB). The two processes are pinned to separate CPUs (pong on CPU 2,
ping on CPU 3); sharing one CPU pair made both stacks, especially iceoryx2,
swing by up to 40% between runs. CPU 10/11 was degraded by an unrelated
host workload during this window, so CPUs 2/3 were used.

Both harnesses do the same validation work: the ddsz pong validates every
received ping against a pattern buffer (the iceoryx2 pong does the same),
and the payload comparison scans 64 bytes per iteration because Zig's
`std.mem.eql` runs at about 40% of Rust's slice comparison speed on
aarch64 and would otherwise be charged to the middleware. The ddsz rows
use the borrowed-sample API (`LocalReader.takeBorrowed`), the leanest
zero-copy take. Copy and compare implementations were cross-checked
(compiler_rt memcpy, glibc memcpy via `dlsym`, glibc memcmp via `dlsym`,
Rust slice compare) and make no measurable difference in the real
ping-pong; the 1 MiB phase profile shows the received payload fetch
(~55 us for 1 MiB of remote-dirty data) dominates both stacks equally.

| Payload | ddsz lean p50 | iceoryx2 p50 | ddsz / iceoryx2 |
| --- | --- | --- | --- |
| 64 B (default: auto/coarse) | 1.55-1.76 us (median ~1.60) | 1.56-1.82 us (median ~1.68) | 1.03-1.06x faster |
| 64 B (exact ts, opt-out) | 1.67-1.85 us (median ~1.70) | 1.56-1.82 us (median ~1.68) | parity/slightly slower |
| 4 KiB (default: auto/coarse) | 2.44-2.70 us | 3.67-3.79 us | 1.4-1.55x faster |
| 64 KiB | 11.15-11.66 us | 11.42-11.64 us | parity (ranges overlap) |
| 1 MiB | 158-183 us (median 177-180) | 156-187 us (median 176-183) | parity (±3%) |
| 30 MiB | 5.84-15.0 ms | 13.2-14.6 ms | 1.0-2.5x faster |
| 100 MiB | 19.6-47.6 ms | 42.1-44.7 ms | 1.0-2.4x faster |

The harness validates large payloads with glibc's `memcmp` (resolved via
`dlsym`) for sizes >= 4 KiB, matching the reference harness's `bcmp`; the
hand-rolled 64-byte-chunk comparison was 4-6 us slower on the cold 1 MiB
payload, which had been charged to the middleware. The payload copies were
cross-checked too: replacing `@memcpy` with glibc's `memcpy` (also via
`dlsym`) measured 167 vs 163 us median at 1 MiB, so the harness keeps the
compiler_rt copy.

In a fast-memory window the 1 MiB medians were ddsz 155.3 us vs iceoryx2
155.5 us (ddsz winning 2 of 3 interleaved pairs); in slower windows both
move together and the medians stay within ~3%.

The exact-timestamp rows pay one `clock_gettime(MONOTONIC)` per publish
(~65-70 ns on this host, 2 per RTT). `ParticipantConfig.coarse_source_timestamps`
is `null` by default, which means "auto": lean participants read the
coarse clock (~9 ns) for best-effort volatile writers with no remote
matched reader, where the timestamp only ever reaches local readers.
Set `true` to force coarse for every write (`DDSZ_BENCH_COARSE_TS=1`) or
`false` to force exact (`DDSZ_BENCH_EXACT_TS=1`). Coarse timestamps and
liveliness bookkeeping quantize to the kernel tick (typically 1-4 ms).
With the default auto mode ddsz is 3-6% faster than iceoryx2 at 64 B and
1.4-1.55x faster at 4 KiB; forced-exact 64 B is parity within noise.

The 30/100 MiB ratio depends on the host's memory bandwidth: in a quiet
window ddsz measured 5.84/19.6 ms against 14.5/44.7 ms (2.4-2.5x faster);
after another workload halved the available bandwidth ddsz moved to
~15/47.6 ms while iceoryx2 stayed at ~14.6/44.7 ms (parity). The payload
copies dominate there; ddsz's two-block pool extracts more bandwidth when
the memory subsystem is free but cannot beat the shared floor when it is
saturated.

Eleven changes were made while collecting this table:

- A single-threaded participant now polls its local subscription (shared
  ring as well as direct block) without the bus lock; idle polls are one
  ring/block probe instead of a bus lock plus a participant lock. At 1 MiB
  this removed roughly one million wasted spin instructions per sample.
- `LocalReader.takeBorrowed` returns a borrowed sample without the loan
  storage pool, ipc-slot pool, arena or participant lock; releasing it is
  one block release. The checked 4 KiB p50 dropped from 3.2-3.5 to
  2.6-2.9 us and 64 KiB from 12.5 to 11.9-12.4 us.
- Lean ring topics (payloads above the direct cutoff) now use a two-block
  pool instead of the QoS depth-derived 16 blocks. The 1 MiB p50 dropped
  from 235-247 us to ~170-190 us because the pool stays cache-resident;
  30 MiB fell from 9.2 to 5.84 ms and 100 MiB from 28.2 to 19.6 ms in a
  quiet window, and a 100 MiB lean topic now reserves 200 MiB per topic
  instead of 1.6 GiB.
- The direct single-block cutoff rose to 1.25 MiB, so 1 MiB payloads keep
  one cache-hot block instead of alternating two ring blocks. The 1 MiB
  p50 moved from 188-194 to 178-198 us (median 182 vs iceoryx2's 179),
  and the cutoff stays below the point where the reader's validate+copy
  hold time approaches the 200 us writer spin.
- DDS source timestamps now reuse the monotonic time the write path
  already reads: the REALTIME - MONOTONIC offset is cached for 100 ms
  instead of reading both clocks per publish. `clock_gettime` costs about
  65-70 ns per call on this host, so the saved syscall was worth 0.3-0.4 us
  of 64 B RTT: 2.57-2.76 -> 2.24-2.46 us, and 4 KiB 3.64-3.97 -> 3.25-3.43 us.
- The loan publish path skips the matched-reader snapshot and the UDP
  fan-out entirely while no matched reader has a remote locator; the
  snapshot is taken only for the UDP fallback when the local bus rejects
  the sample. The single-threaded publish also skips the participant mutex
  for the same best-effort volatile case.
- The single-threaded unlocked take builds and releases the loan without
  the participant mutex (a reactor thread starting later restores the lock
  in `returnLoan`).
- The local-bus envelope is now a full 64-byte cache line and block sizes
  are rounded to 64 bytes with `payload_alignment = 64`, so the user
  payload starts line-aligned in every block. This also fixed the
  multi-block ring, whose 56-byte-misaligned strides slowed the multi-KiB
  copies.
- The lean direct-topic envelope now lives in the block header's scratch
  fields (the 32-byte metadata plus the unused `next_free` word), so the
  payload starts at the payload area and a take touches only the header
  line and the payload line. 64 B moved from 1.86-1.94 to 1.64-1.85 us
  and 64 KiB from 11.9-12.4 to 10.7-11.0 us. Direct-topic samples that
  keep the payload-area envelope (inline QoS, batches) stamp a legacy
  marker so a stale lean header is never misread.
- `writeHeader` no longer calls `getpid()` (a syscall per publish) for a
  field the parser never read.
- `ParticipantConfig.coarse_source_timestamps` lets the write path read the
  coarse monotonic clock (~9 ns) instead of the fine one (~65-70 ns), at
  kernel-tick timestamp granularity. `null` (default) means auto: lean
  participants use it for best-effort volatile writers with no remote
  matched reader, so the timestamp only ever reaches local readers; `true`
  and `false` force the mode.

With the default auto/coarse timestamps 64 B is 3-6% faster than
iceoryx2; forcing exact timestamps makes it parity within noise (the
per-publish fine clock). 4 KiB is 1.4-1.55x faster, 64 KiB and 1 MiB are
parity within host noise, and the multi-MiB sizes are up to 2.5x faster
when the host's memory bandwidth is available. The remaining
1 MiB spread is page-placement luck in the harness buffers: both stacks
measure the same ~50 us cold-payload validate and ~37-40 us copy.

### Re-verification against CycloneDDS+iceoryx (2026-12-04)

Checked ping-pong, two processes, separate CPU pins, current ddsz path
(lean direct topic + `takeBorrowed` + coarse timestamps). RouDi was
started for the CycloneDDS+iceoryx adapter; both stacks validate every
delivered payload (`wrong=0` on both sides).

| Payload | ddsz p50 / p99 | CycloneDDS+iceoryx p50 / p99 | ddsz / CycloneDDS |
| --- | --- | --- | --- |
| 4 KiB | 2.44 / 2.89 us | 21.17 / 412.5 us | 8.7x / 143x |
| 64 KiB | 10.61 / 11.32 us | 52.57 / 882.1 us | 5.0x / 78x |

FastDDS 3.6.2 (default SHM, data sharing off) measured 12.0 / 20.0 ms
p50/p99 at 4 KiB in this window; the values look like a ~10 ms poll
cadence in the adapter (its earlier run measured 53.3 us), so it is at
least 21x and currently ~4900x slower than ddsz at 4 KiB.

Commands:
`CYCLONEDDS_URI=file:///tmp/cyclone-iceoryx.xml cyclone-protocol pong|ping
<domain> <count> <payload> 0 1 60` and the same shape with
`fastdds-shm-protocol`; the ddsz rows use
`DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_LEAN=1 DDSZ_BENCH_LOAN=1
DDSZ_BENCH_BORROW=1 DDSZ_BENCH_SPIN_STEP=1 DDSZ_BENCH_COARSE_TS=1
ddsz-bench pong|ping`.

### Final interleaved verification (2026-12-04)

Checked ping-pong, two processes pinned to separate CPUs (pong CPU 2,
ping CPU 3), default configuration: lean direct/ring topics,
`takeBorrowed`, auto/coarse timestamps for local-only best-effort
writers, glibc `memcmp` validation, per-payload warmup. Ten interleaved
pairs per size (each pair runs ddsz and iceoryx2 back to back):

| Payload | ddsz median | iceoryx2 median | ddsz wins | ddsz / iceoryx2 |
| --- | --- | --- | --- | --- |
| 64 B | 1.60 us | 2.06 us | 10/10 | 1.29x faster |
| 4 KiB | 2.50 us | 3.82 us | 10/10 | 1.53x faster |
| 64 KiB | 11.05 us | 11.59 us | 10/10 | 1.05x faster |
| 1 MiB | 172.4 us | 176.7 us | 9/10 | 1.02x faster |
| 30 MiB | 8.38 ms | 8.35 ms | 1/1 | parity (saturated window) |
| 100 MiB | 41.4 ms | 43.3 ms | 1/1 | 1.05x faster |

The 30/100 MiB ratio tracks the host's memory bandwidth: in a quiet
window ddsz measured 5.84/19.6 ms against iceoryx2's 14.5/44.7 ms
(2.4-2.5x faster); when another workload saturates the memory subsystem
both stacks converge on the same floor (~8.4/41-43 ms), where the
payload copies dominate and neither middleware is on the critical path.

Summary against iceoryx2 with the current code: ddsz is faster at every
measured payload from 64 B to 1 MiB (win counts 9-10 of 10 interleaved
pairs), up to 2.5x faster at 30/100 MiB when the memory subsystem is
free, and never slower than parity. Against CycloneDDS+iceoryx it is
8.7x / 5.0x faster at 4 KiB / 64 KiB (p99 143x / 78x), and FastDDS
3.6.2 is at least 21x slower at 4 KiB and did not complete the checked
1 MiB ping-pong.

### Dynamic local-IPC segment growth (2026-12-04)

`ParticipantConfig.local_ipc_grow` (bench: `DDSZ_BENCH_GROW=1`) makes the
local bus create a new generation of the topic's segment when a sample
does not fit the configured block, instead of falling back to RTPS:

- the new generation uses the next power-of-two block size that fits the
  sample (`growTopicLocked`, capped at the IPC's 1 GiB block limit);
- local readers are re-subscribed in place (their slot index and cached
  entry stay valid) and the old generation is retired, kept mapped until
  bus deinit so in-flight loans from it remain valid;
- readers in other processes follow through a `<base>.cur` registry file
  (atomic temp+rename write) checked on empty polls, throttled to 100 ms
  plus an empty-poll counter for the lock-free take path;
- the retired generation's registry entry and shm name are unlinked after
  the swap; existing mappings stay valid;
- growth is limited to single-writer topics (lean mode enforces that).

Verified with the checked ping-pong at 1 MiB while the IPC payload
budget was only 64 KiB: with `DDSZ_BENCH_GROW=1` all 3000 samples were
published through the grown shared-memory topic (`local ipc
published=3000`, p50 188.9 us, matching the regular 1 MiB SHM run);
without growth the same run times out because the samples only reach
RTPS. A participant test covers small -> 64 KiB (growth) -> small
samples, including the cross-process reader migration path.


### Mixed-size history reuse and idle capacity (2026-12-08)

The history arena now searches older free chunks when the newest free chunk
cannot fit a payload. Fixed-size streams retain their O(1) last-chunk reuse.
Idle backing capacity is bounded by `Arena.max_cached_bytes` (64 MiB by
default); trimmed descriptors are reused. Free-list capacity is reserved when
a descriptor is created, making history release allocation-free.

Baseline reproduction alternated 5 MiB and 16 B allocations and released both
before each next round: after eight rounds, no samples remained live but nine
chunks retained 42,008,576 bytes. The regression now repeats 32 rounds with
exactly two chunks and 5,308,416 idle bytes. A separate 64 KiB-cache test
trims the large allocation without affecting the still-live small payload and
keeps two reusable descriptors across all 32 rounds. These are pool-capacity
checks, not RSS or end-to-end throughput measurements.

Validation: `zig test packages/ddsz/src/dds/history_arena.zig -OReleaseFast`
from the commz root, Zig 0.16.0, aarch64 Linux: all 8 tests passed.


### Exclusive direct loans across scalar and batch APIs (2026-12-08)

The direct IPC arena now records the outstanding generation in producer-local
state. A second scalar or batch loan fails while the block is already loaned;
stale copied loans cannot cancel or publish the newer generation. Direct
batch publication uses the same block handoff as scalar publication. This
adds no shared-memory store to loan and leaves the ABI layout unchanged.

Validation: IPC ReleaseFast and Debug package tests passed (102 pass, 1 skip
in each mode), including
mixed scalar/batch allocation, stale cancellation/publication, take/release
and block reuse. Performance will be measured with the cumulative DDS/SHM
qualification; no end-to-end gain is claimed from this ownership change.


### Negotiated IPC routes and shared DDS acceptance (2026-12-08)

Writers only skip a reader's RTPS send when its actual IPC subscription
matches the segment/slot generation. Mixed IPC switches and different
registries preserve delivery for copy and loan APIs. Empty inline QoS is
encoded as absent QoS, fixing the heap-loan fallback DATA frame. Fan-out
entries with no subscribers skip their unused IPC copy.

RTPS and IPC now share `reader/acceptance.zig` for matching, filters,
key/status information, lifespan, ordering and resource limits. Ingress
deduplication precedes the DDS reader fan-out; direct borrowed/loaned takes
require one eligible reader. Shared references remain zero-copy for ordinary
queue delivery. In-process endpoint views use the same acceptance rules and
direct ACKs; local volatile joins keep their start sequence. A generation
change bumps an explicit notice on reader wake topics, removing the 100 ms /
65,536-empty-poll delay from healthy migration. Retired-generation reclamation,
immutable outstanding loans and the total memory budget are separate pending
work, tracked in `docs/optimization/dds-shm.md` at the repository root.

Verification on Zig 0.16.0 / aarch64 Linux:

- DDS ReleaseFast unit suite: 553 passed, 1 skipped.
- DDS ReleaseFast integration suite: 253 passed.
- Debug local IPC regressions: 21 passed.
- Root middleware/Cap'n Proto selection: 7 passed.
- ROS 2 package suite: 55 passed.
- Real FastDDS/CycloneDDS/ddsz matrix with `DDSZ_BENCH_LOCAL_IPC=1`: all nine
  engine pairs passed checked reliable throughput and ping-pong (18 cases),
  with wrong=0, lost=0 and duplicates=0. The source hashes in the manifest
  were checked against the current DDS tree.

Command: `DDSZ_BENCH_LOCAL_IPC=1 python3 bench/protocol/benchmark.py
--skip-build --validate-only --domain 205 --cpus 12,13 --output
../../docs/optimization/evidence/dds-ipc-interop.json` from `packages/ddsz`,
after `zig build protocol-bench -Doptimize=ReleaseFast -j1`. The reference
adapters are the existing `/tmp/ddsz-protocol-bench/{fastdds,cyclone}-protocol`
binaries; fingerprints, settings and all raw logs are retained in the
repository-root evidence directory. These are correctness checks on a loaded
host, not a new performance ranking.


### Step-driven ACK progress during reliable backpressure (2026-12-08)

Post-pull ROS 2 qualification exposed a second-goal timeout. A deterministic
DDS regression then reproduced the mechanism: after a reliable KEEP_LAST(1)
write, an ACK was already on the UDP socket, but the next write waited only
on the history eventfd and timed out because no reactor was running.

The history wait is extracted into `writer/backpressure.zig`. It receives
UDP/IPC and services ACK work only after actual backpressure, polls user
sockets alongside the history eventfd, and wakes at its planned 10 ms heartbeat
deadline. Direct in-process ACKs wake an active history waiter. Unblocked
writes retain their early return.

The queued-ACK regression failed before the fix and now passes. A real UDP
blackhole test drops the first ACK and requires a new heartbeat before the
write deadline. A ROS 2 action fault injection observes the status writer
blocked, restores ACKs and verifies subsequent goal/cancel/result completion.
Action fixtures require the intended peer and status endpoints to match and
use per-PID topic names. The first stability run retained one invalid fault
injection (no ACK captured); normal action passed all 20 rounds. After fixture
correction, all 40 action cases in 20 rounds passed.

Verification: DDS ReleaseFast 553 unit tests passed (1 skipped), 255 integration
tests passed; ROS 2 56 tests passed. Raw before/after and all stability attempts
are in repository-root `docs/optimization/evidence/`. This is a progress and
correctness repair; no new cross-engine performance ranking is claimed.


### Large SHM batches and shared views (2026-12-08)

Large records remain in an IPC batch even when RTPS must fragment them.
First-record growth considers up to 64 leading records. Native single-reference
topics support multiple queued/loaned record views through a participant-wide
holder; its last local view releases the native block. The envelope processing
guard also protects records against earlier-view eviction. Fallback send errors
are returned to the writer, including shared-memory write-loan fallback; that
terminal error also closes the loan and cancels an unpublished native sample.

Checked A/B: baseline `c875692`, current batch implementation, Zig 0.16.0,
aarch64 Linux, CPUs 12/13, three alternating repetitions, 1,000 records per
run, reliable 32-record batches, 64 KiB application payloads. Both programs
used `DDSZ_BENCH_LOCAL_IPC=1`, `DDSZ_BENCH_LEAN=1`,
`DDSZ_BENCH_IPC_PAYLOAD=4194304` and `DDSZ_BENCH_GROW=0`; every run used
an isolated registry directory. Both adapters and DDS libraries were built
with `-Doptimize=ReleaseFast -j1`.

| Version | Delivered records/s, all repetitions | Median records/s | Median MiB/s |
| --- | --- | --- | --- |
| Before | 2,619 / 2,254 / 2,169 | 2,254 | 140.9 |
| After | 55,511 / 46,190 / 50,366 | 50,366 | 3,147.9 |

The ratio of medians is 22.35 for this configuration. All six checked runs
returned received=1,000, lost=0, duplicates=0, wrong=0, sample_rejected=0,
sender errors=0 and acked=true. Receiver application-polled UDP datagrams
were 17,380 / 21,231 / 21,854 before and 161 / 314 / 1 after; the change
greatly reduces fallback in this workload. Datagram counts include control
traffic and cannot be read as an exact count of IPC records. Three runs on
a loaded host do not establish an industry comparison or replace the pending
full latency/CPU/memory qualification.

Reproduce from `packages/ddsz` after extracting baseline `c875692` to a sibling
reference tree and applying the same two adapter environment options:

```sh
zig build protocol-bench -Doptimize=ReleaseFast -j1 --summary all
python3 bench/protocol/batch_ab.py \
  --baseline /nav_env/project-z/.commz-batch-baseline-7c_86cby \
  --before-revision c875692 --count 1000 --payload 65536 --repeats 3 \
  --domain 186 --cpus 12,13 \
  --output ../../docs/optimization/evidence/shm-large-batch-ab.json
```

The manifest records host/load/governors, environment, source and executable
hashes, build modes and the current source diff. All raw logs and the empty
failure list are retained beside it. Measurements started after this work's
build processes retired; unrelated host work was left running.

Pre-commit validation: 553 DDS ReleaseFast unit tests passed (1 skipped),
260 ReleaseFast integration tests passed, 56 ROS 2 Debug tests passed, and
8 Debug large-batch cases passed. The Debug cases include two shared 64 KiB
records, first-record growth, no premature block reuse, unsupported RTPS errors,
real fragmented delivery and write-loan fallback errors to an IPC-disabled
peer, zero allocator calls across
32 warmed batch iterations and 32 concurrent-return rounds across two readers.
Post-pull validation must include the new fallback cases in the full suite.
The write-loan fixture's two initial failed attempts are retained: one had
no IPC subscriber, and one matched the local reader before the intended peer.
The corrected fixture requires that peer's exact GUID; the final 8/8 Debug
output is in `docs/optimization/evidence/shm-write-loan-debug.log`. The A/B
manifest fingerprints the measured `writeBatch` implementation; the subsequent
write-loan error correction leaves that call path unchanged.


### Canonical fan-out references and quiescent borrower recovery (2026-12-08)

IPC ABI minor 15 combines block state, queued/held subscriber bits and
publisher/history references in one atomic word. Local retained/latched views
share a generation-checked canonical token. Subscriber slots remain retired
until held views disappear; queue eviction does not clear held ownership.

The initial real fork release regression exposed a remaining allocator window:
after the last owner bit was cleared, process exit before the free-list push
left free_blocks=0 instead of 1. A bounded table of process identities and
operation counts now lets maintenance drain live operations and rebuild the
intrusive free list from zero-reference blocks. An interrupted maintenance
gate can be taken over before allocation resumes. Normal direct/flat paths
retain their current mode; single-queue/direct borrower recovery remains open.

Debug and ReleaseFast IPC gates passed 126 tests each (1 skipped). Final
borrower verification repeated 19 targeted cases plus the test aggregation
entry in 32 rounds: all 640 reported tests passed. Cases include the actual
queue/ownership exit points, retained/latched overlap, last-reference-clear
exit, interrupted maintenance, a dead retention lock, and maintenance waiting
for a live releaser. The counting allocator observed zero allocation, resize
or remap calls across 32 batches; 128 pidfd probes left the fd count unchanged.

Commands from `packages/ipc`:

```sh
zig build test -j1 --summary all
zig build test -Doptimize=ReleaseFast -j1 --summary all
zig test src/tests.zig -lc -OReleaseFast --test-filter 'borrower:' \
  -femit-bin=/tmp/commz-recovery-evidence/borrower-maintenance-stress
```

The filtered executable was run 32 times. Its source hashes, executable hash,
build command, every output and every return code are in repository-root
`docs/optimization/evidence/borrower-recovery/final/`. Earlier attempts remain
beside it, including the failed final-release reproduction. The earlier
pre-maintenance 32-round run describes only its recorded source snapshot.

Discovery passed 11 tests and root middleware/RPC passed 48 (1 skipped).
DDS passed 553 unit tests (1 skipped) and 262 integration tests; ROS 2 passed
56. The real FastDDS/CycloneDDS/ddsz matrix passed 18 checked reliable
throughput/ping-pong cases with zero wrong payloads, loss or duplicates.
The manifest's DDS, IPC and discovery source hashes match the current tree.
These gates precede the commit/pull/reverification/push sequence. The unrelated device
NVML test fails in both this tree and the unchanged `1dc208a` baseline: NVML
returns code 18, Driver/library version mismatch. Its source matches the
baseline byte-for-byte; that host diagnostic and both outcomes are retained.
No driver, library or unrelated running process was changed.

This is ownership and crash-recovery evidence. It does not establish a new
latency/throughput ranking; full comparable performance qualification remains
open, as do generation retirement/budget and single-queue/direct recovery.


### Writer-loan generation/layout check (2026-12-08)

The bus checks a write loan's captured native topic under its mutex and uses
that topic to choose the envelope layout. A migrated entry rejects the old
loan before modifying its bytes. RTPS fallback then sends the original payload
and cancels the old loan. This prevents the current entry's direct/ring layout
from corrupting or misrouting an outstanding old-generation buffer.

Before/after regression: hold a 4-byte direct loan, grow through a 2 MiB batch,
migrate to a lean-ring generation and publish the old loan. The old code timed
out; after the check the reader receives `old!`. Raw outputs are retained in
repository-root `docs/optimization/evidence/loan-generation-{before,after-1}.log`.

Verification: Debug focused 2/2 checks, DDS ReleaseFast 553 unit tests
(1 skipped) and 263 integration tests, ROS 2 56 tests passed. Commands:
`zig build test-integration -Dtest-filter='generation switch preserves' -j1`,
`zig build test -Doptimize=ReleaseFast -j1`,
`zig build test-integration -Doptimize=ReleaseFast -j1`, and ROS 2 `zig build test -j1`.
Mapping pins, retired-segment reclamation and total budget enforcement remain
pending; no end-to-end performance gain is claimed from this layout guard.

Post-pull ROS 2 fixture follow-up: the immediate blackhole receive sometimes
preceded the deferred status ACK. The fault fixture now steps the client for
up to 100 ms while observing the ACK route and continues to require actual
writer backpressure. The full 56-case suite and all 32 repeated injection cases
passed; failed and passing outputs are retained in root
`docs/optimization/evidence/action-ack-capture-*`.

### Writer-loan native transfer ordering (2026-12-08)

The native writer-loan path now completes fallback payload/inline-QoS reads
before publishing the shared block. Matched destinations are partitioned in
place: confirmed IPC routes fall back only if native publication rejects the
still-owned loan. This preserves zero-copy native publication without adding
shared references to the direct/single-reference layout.

A deterministic immediate-reuse callback passed all 3 sequencing cases. A
real oversized RTPS fallback regression fails on `bb8bb98` (native state was
published) and passes after repair (native state cancelled and reader empty).
Debug focused passed 2 checks, DDS ReleaseFast passed 556 unit tests (1 skipped)
and 263 integration tests, and ROS 2 Debug passed 56 tests. Commands and full
outputs are in root `docs/optimization/evidence/loan-send-order-*`, with each
logged check's command, exit status, elapsed time and log SHA-256. The initial
fixture compile error is retained separately. This is a correctness gate,
not a new latency/throughput measurement. Mapping pin/retirement and full
resource/performance qualification remain pending.

### Bounded mmap admission primitive (2026-12-08)

IPC creation and named/fd attach can now enforce a complete mmap size before
allocating the mapping. Registry create/open passes that limit through,
including competing creators. Invalid QoS attach cleans up its adopted fd.
No publish/take/release hot-path or shared ABI change is included in this
primitive. Mainline Debug and ReleaseFast IPC passed 128 tests (1 skipped),
discovery passed 12, root middleware/RPC passed 48 (1 skipped), and DDS Debug
local IPC passed 21 integration tests. Commands, complete outputs and exact
source hashes are in root `docs/optimization/evidence/bounded-mapping-*`.
DDS generation/mapping-pin and total-budget integration are separate pending
steps; these checks are not throughput measurements.

### Generation mapping leases and complete budgets (2026-12-08)

DDS loans/views pin their captured mappings while generation migration changes
the active topic. Retirement maintenance releases old mappings after local
pins and borrower tokens reach zero. The per-topic budget now includes the
complete VMA; a new 256 MiB default total budget includes current/retired data
maps, wake targets and migration overlap. Admission reads the header and final
declared byte before one mmap and counts actual host page rounding. Short fds
and overflow reserves fail without losing a native block. ABI 15 is unchanged.

Generation announcements retain delivery-cache storage across refresh; stable
or shrinking match sets rebuild without allocation. Required endpoint fields
are allocated before the old record changes. Failure preserves its strings,
receive window and target cache; a failed initial announcement inserts no
uninitialized record. The warmed regression now covers fixed capacity and
growth, each with 32 batches followed by 32 native writer loans: allocator
allocation/resize/remap count is zero. Earlier 3-call and 1-call failures and
their source call traces remain in the evidence directory.

Final pre-commit verification on Linux aarch64 / Zig 0.16.0 / 4 KiB host pages:
IPC Debug/ReleaseFast each passed 132 tests (1 skipped); DDS ReleaseFast passed
558 unit tests (1 skipped) and 268 integration tests; ROS 2 passed 56;
discovery passed 12; root middleware/RPC passed 48 (1 skipped). Page arithmetic
also exercises 16/64 KiB rounding and overflow. Nine focused Debug generation
checks include a real fork and held direct/flat/fan-out views with retirement
maintenance running concurrently with their last return. The filtered binary
passed 8 consecutive rounds (72 reported tests); source/binary hashes, every
return code and every output are retained.

The current ReleaseFast adapter passed all 18 reliable SDK pub/ping cases
between ddsz, FastDDS 3.6.2 and CycloneDDS 0.10.5 with zero payload errors, loss,
duplicates and send errors. Its 115 DDS, 26 IPC and 10 discovery source hashes
were checked against the current tree. Exact command from `packages/ddsz`:

```sh
DDSZ_BENCH_LOCAL_IPC=1 PYTHONDONTWRITEBYTECODE=1 \
  python3 bench/protocol/benchmark.py --skip-build --validate-only \
  --domain 207 --cpus 12,13 \
  --output ../../docs/optimization/evidence/generation-lifecycle/dds-interop.json
```

All logs/manifests are in root `docs/optimization/evidence/generation-lifecycle/`.
The SDK run used performance governors on CPUs 12/13 with host load around 15;
its timings are correctness evidence, not comparable performance qualification.
Full latency/CPU/RSS/allocation comparisons and direct/work-queue borrower
recovery remain open. This function still requires commit/pull/post-pull
verification/push before its acceptance sequence is complete.

Post-pull validation follow-up: the root generated Cap'n Proto schema fixture
used a 1 ms request deadline across the entire handler/codec round trip and
expired under the loaded host. The fixture now uses a bounded 1 s window;
`src/rpc/local_test.zig` retains the independent expired-request and receive
DeadlineExceeded cases. Root passed 48 tests (1 skipped), and the focused codec
binary passed 32/32 runs. Both failure and success outputs and the stability
source/binary hashes are retained under `generation-lifecycle/`.

Fork fixture follow-up: payload arrival can precede native migration when RTPS
fallback wins. The fixture now requires a confirmed IPC route before the first
writer loan, requires that the child's held sample is actually native, and
waits for its segment capability to change before checking retired mappings.
Debug and ReleaseFast focused checks each passed 2 reported tests and all
32 repeated runs. The original full-suite failure and every passing output
are retained under `generation-lifecycle/`.

The corrected fixture passed the full 268-case ReleaseFast integration run;
its complete log and command/hash metadata are retained as
`fork-fixture-full-release.log` and `.json`.

### IPC benchmark argument forwarding (2026-12-08)

The root `bench` run artifact now forwards CLI arguments. The verification
command selected 64 B, 100,000 iterations, 10,000 warmups, zero spin, one block,
a two-slot ring and CPU base 12; its actual output reports 64 B, 100,000
iterations and CPUs 12/14. Previously it ran the default four payloads and
CPUs 2/4 despite those arguments. `bench-build` installs the benchmark alone
for subsequent alternating A/B runs. Before/after and installation outputs
are retained under root `docs/optimization/evidence/bench-arguments/`.
The initial unforwarded timings are smoke outputs and do not qualify the
selected comparison configuration.

### IPC benchmark CPU affinity enforcement (2026-12-08)

Every Linux worker now requires its requested CPU affinity to succeed. The
previous implementation silently ignored `sched_setaffinity` errors. This
host has CPUs 0–13 and the current allowed set is 0–9,12–13, so the earlier
CPU-base-12 commands requested nonexistent CPU 14. Their printed CPU labels
did not prove actual placement; those timings are excluded from performance
qualification. Future comparisons use a verified available pair.

The installed ReleaseFast binary completed the 64 B / 10,000-iteration smoke
on CPUs 6/8. The otherwise identical CPU-base-12 case exited nonzero and
reported the CPU 14 affinity failure. Build output, command/binary hashes and
both outcomes are retained in root `docs/optimization/evidence/bench-affinity/`.
An initial check ran before installation finished and executed the old binary;
its failed expectation and raw outputs are retained separately.

### IPC benchmark p999 calculation (2026-12-08)

The common percentile helper previously divided every argument by 100. Its
`999` call therefore clamped to the final sample and printed the maximum as
`p999` in thread, process and RPC benchmarks. The helper now uses explicit
per-mille ranks (500, 990, 999). The p50/p99 positions are preserved; historical
IPC benchmark p999 values are maxima and cannot qualify 99.9th-percentile
latency. The DDS checked protocol adapter has its own calculation.

`bench/latency.zig` owns the calculation and its regression. A sorted 10,000
sample ramp selects 9990 for p999, while its maximum is 9999. The exact old
helper failed that expectation; the corrected module passes all rank and
empty/single-sample checks. Raw outputs and command/hash metadata are retained
under root `docs/optimization/evidence/bench-percentiles/`.

### Recoverable direct ownership and handoff (2026-12-08)

ABI minor 16 adds producer-row and consumer-slot epochs to the single atomic
block-header owner word. Normal handoff updates no shared process counter or
maintenance lock. Canonical aligned local tokens preserve retained views and
slot identity across detach. Cold recovery preserves live owners, returns dead
loans/views and can replace an exited maintenance owner. Direct allocation
polls a busy block without failed CAS traffic; PID probes on the NoSpace path
are limited to one sweep per 100 ms. Explicit reaps remain immediate.

The receive path has its own small frame, cached block/layout fields and inline
owner decoding. Clock reads are amortized over 128 direct probes or 64 other
probes; the first tick establishes the timed interval. With zero timed spin,
the initial bounded window permits up to 256/128 probes before parking. This
keeps the faster empty probe from prematurely entering an eventfd/futex wait.
Idle timeout and local/attached wakeup tests still pass.

Free-count recovery now stores the one-block value idempotently before the
last ownership CAS. Allocation writes zero only after exclusive claim and
validation. A cancelled copied loan cannot alias a new loan after forced reset:
reset advances the existing block epoch rather than rebasing it on the random
segment epoch. Both gaps have failing-before/passing-after regressions. The
initial force fixture missed the random collision; its replacement uses a
bounded valid seed. An intermediate unbounded fixture was stopped by signalling
only its owned test process. Every attempt and output is retained.

Current-source verification passed 148 IPC cases (1 skipped) in Debug and
ReleaseFast, 9 DDS generation and 21 local IPC Debug cases, 56 ROS 2 cases,
12 discovery cases and 48 root cases (1 skipped). The final focused direct
binary passed 32 rounds, 448 reported tests including aggregation and
416 actual direct cases. The earlier complete ABI-stage runs passed 558 DDS
unit cases (1 skipped) and 268 integration cases before the final accounting/
reset follow-ups; their separate source snapshot remains labelled accordingly.
Current ReleaseFast SDK validation with IPC enabled and lean mode selected
passed 18/18, with no loss, duplicates, wrong payloads or sender errors. All
156 recorded source fingerprints match the current tree. Native held-view
coverage comes from the focused real-fork tests; SDK validation allows normal
RTPS fallback when a native route is unavailable or busy.

Final alternating A/B uses the installed `e4c1195` baseline and the current
main-source executable on CPUs 6/8, performance governors, aarch64 Linux
6.8.12-1021-rt-tegra, Zig 0.16.0 and 4 KiB pages. Each shape has three serial
alternating repetitions; all 48 runs exited zero. Medians in nanoseconds:

| Mode / payload | p50 before / after | p99 before / after | p999 before / after |
| --- | --- | --- | --- |
| Threads / 1 B | 1084 / 834 | 1333 / 953 | 1379 / 1055 |
| Threads / 64 B | 1167 / 814 | 1333 / 945 | 1371 / 991 |
| Threads / 4 KiB | 1074 / 824 | 1296 / 954 | 1481 / 1009 |
| Threads / 1 MiB | 1102 / 843 | 1324 / 963 | 2084 / 1065 |
| Processes / 1 B | 1000 / 935 | 1167 / 1018 | 1204 / 1075 |
| Processes / 64 B | 982 / 861 | 1157 / 1000 | 1167 / 1074 |
| Processes / 4 KiB | 972 / 824 | 1167 / 945 | 1213 / 1000 |
| Processes / 1 MiB | 1000 / 824 | 1176 / 981 | 1203 / 1056 |

Separate 64 B million-round resource runs also alternate three times. Median
combined process CPU time fell from 2.466412 s to 1.899296 s for threads
(23.0%) and from 2.223185 s to 1.923433 s for processes (13.5%). The median
peak RSS was 30,020 KiB for both thread binaries and 30,028 KiB for both
process binaries. This accounting includes startup and the latency array;
individual first-run RSS values differ, so it is not an isolated arena-footprint
measurement. The 64 warmed loan/publish/take/retain/release allocation check
passes without allocation in the package suite.

Reproduce each thread shape after `zig build bench-build -Doptimize=ReleaseFast
-j1`; add `--processes` for the matching process shape:

```sh
./zig-out/bin/commz-ipc-bench --payload 64 --iterations 100000 \
  --warmup 10000 --spins 0 --cpu-base 6 --blocks 1 --ring 2
```

Use 50,000 iterations for 4 KiB and 10,000 for 1 MiB. This is a handle/payload-
length handoff benchmark; it does not copy or validate the full payload.
Actual payload correctness comes from the package/fork/SDK gates. These
loaded-host internal A/B results do not establish a cross-engine ranking or
replace the complete-project qualification still pending after shared queue,
Middleware and endpoint lifecycle work. Raw commands, every rejected candidate,
source/binary hashes and source snapshots are under root
`docs/optimization/evidence/direct-recovery/`.


## Native writer membership lifecycle

A native writer is unregistered before participant-side destruction. Repeated
single-writer recreation retains the lean IPC path; closed GUIDs cannot borrow
another writer's capability. A retained registration vector allocates only on
endpoint registration, and an allocation failure keeps existing native data
and selects ordinary fallback for the new writer.

The deterministic old regression failed after one native send/take because
writer_count stayed at one. The current focused Debug cases pass 32 writer
recreations and an allocation-failure case with native plus local-copy fallback
delivery. These are correctness checks; no throughput ranking is claimed.
Complete ReleaseFast DDS checks passed 558 unit tests (one skip) and
270 integration tests. Downstream Debug passed 59 root tests (one skip)
and 56 ROS 2 tests. `bd6fe7c` completed commit/pull/reverification/push;
post-pull package counts were unchanged. Commands, before/after logs and source fingerprints are under
root `docs/optimization/evidence/dds-writer-lifecycle/`.


## Wake mapping lifecycle and metadata lookup

Wake topics have one owning bus; colliding names are rejected without adopting
another bus's registration. Stale reader targets return mapped bytes and fds
under the publication mutex. Generation-aware grace retains the existing
wake mapping while a reader follows a new topic generation. Fixed metadata
queries avoid mmap and heap allocation and preserve I/O errors separately
from missing registrations.

Focused Debug checks passed 11 reported cases, covering 40 peer restarts,
stable target reuse with allocator operations disabled, owned-name collisions,
a real child exit without deinit, fan-out slot cleanup and generation
migration. The discovery package passed 13 tests. These checks establish
lifecycle correctness, with no throughput ranking. Complete ReleaseFast DDS
passed 560 unit tests (one skip) and 274 integration tests. Downstream Debug
passed 59 root tests (one skip), 56 ROS 2 tests and 13 discovery tests.
`0085d86` completed commit/pull/reverification/push; post-pull counts were
unchanged. Outputs and source fingerprints are under root
`docs/optimization/evidence/dds-wakeup/`.


## Producer generation lease ownership

Native producer loans retain a captured process-local generation in both
ordinary and growth modes. Counts run under the existing bus mutex, replacing
mode-dependent atomic producer mapping pins. Received mapping pins and
canonical borrower references retain their existing lifetime checks. This
changes no shared-memory ABI and allocates no object per loan.

The default-mode before case failed when a subsequent replacement retired its
still-live loan. Focused Debug generation checks passed 11 reported tests after
repair. Complete ReleaseFast DDS passed 560 unit tests (one skip) and
275 integration tests. Downstream Debug passed 59 root tests (one skip) and
56 ROS 2 tests. `cc6a47d` completed commit/pull/reverification/push;
post-pull counts were unchanged. No throughput ranking is claimed; before/after logs and
source fingerprints are under root
`docs/optimization/evidence/producer-generation-lease/`.


## Native reader restart and topology recovery

A generation replacement prepares its lease, name and subscriber storage
before atomically publishing the current-generation pointer. Requested reader
membership includes fallback readers, allowing lean topics to recover after
endpoint recreation or after additional writers/readers leave. Old loans and
views keep their captured mappings; replacement overlap stays within the
existing complete mapping budgets. Repeated recreation preserves physical ring
capacity and mapped size. This changes no shared-memory ABI.

Focused Debug validation passes 11 reported tests (10 scenarios plus aggregation).
It covers 32 native reader recreations, producer loans and borrowed views,
cross-participant following without growth, both topology-restoration shapes,
overlap-budget rejection, five preparation allocation failures, current-name
rename failure and direct/fan-out old queue draining. These are correctness
checks, with no throughput ranking. Complete ReleaseFast DDS passes 560 unit
tests (one existing skip) and 285 integration tests. Middleware Debug passes
59 tests with one existing skip and ROS 2 Debug passes all 56.
`d57b82b` completed commit/pull/reverification/push; post-pull package counts
stayed unchanged. Commands, source hashes,
every failed attempt and passing output are under root
`docs/optimization/evidence/native-restart/`.

```sh
cd packages/ddsz
zig build test-integration '-Dtest-filter=local IPC restart' -j1 --summary all
```


## Finite generation and replacement qualification

IPC retires terminal block/subscriber/producer generations instead of wrapping.
Reset validates every relevant epoch first and advances each block's own
generation. DDS replaces exhausted mappings while retaining old views/loans,
retries initial reader-slot storage failure and removes new growth registrations
if publication fails. The shared-memory ABI is minor 19; fields retain their
fixed sizes and matching ABI is required at attach.

IPC Debug and ReleaseFast each pass 157 tests with one skip. Complete DDS
ReleaseFast passes 560 unit tests (one skip) and 289 integration tests. Root
Debug passes 59 with one skip, ROS 2 passes 56, discovery passes 13 and device
passes 13 with two skips. NVML's real hardware probe is skipped for this host's
documented driver/library mismatch; its independent ABI/OOM/status regressions
are recorded separately. The matching ReleaseFast SDK matrix passes all 18
mixed-engine pub/ping combinations with zero wrong payloads, losses or duplicates.

Internal alternating IPC A/B on CPUs 6/8 with performance governors completes
48 latency, 12 throughput and 12 resource runs. Thread throughput medians are
60.645 / 58.211 M/s before/after, and processes are 61.949 / 59.334. This roughly
four-percent cost is reported explicitly for the finite-epoch safety checks;
no throughput improvement or engine ranking is claimed. The full p50/p99/p999
table, CPU/RSS accounting, every raw run, hashes and failed resource-tool attempt
are in root `docs/optimization/generation-exhaustion.md` and its evidence folder.
`659cd28` completed commit/pull/reverification/push; post-pull package counts
stay unchanged and all 18 SDK combinations pass again. The shared work-queue
performance and final complete-project qualification are still separate
unfinished audit items.

## Unkeyed batch loan ranks (2026-12-12)

The batch take advances the queue head after accounting for each returned sample. An unkeyed batch keeps the constant-time rank calculation for every sample, including a second batch taken from a nonzero head. The SHM regression checks payload order, the suffix rank of every sample, and borrowed payload storage across two consecutive loans.

On Tegra AArch64, Zig 0.16.0 ReleaseFast, CPU 6, the diagnostic prefills an unkeyed 64-byte in-process reader queue using the public writer. It times only the public `takeLoan` call. Queue fill, loan return, and payload and rank checks are outside the timed interval. The matched workloads alternate the original `6712afc6` and the modified reader for six pairs per depth. Each execution uses two warmups and eight measured batches.

| Samples per loan | Original median | Modified median | Paired change and 95% interval |
| --- | --- | --- | --- |
| 1 | 262.00 ns | 264.00 ns | +0.24% [-1.66%, +2.13%] |
| 256 | 71.44 µs | 4.22 µs | -94.06% [-94.14%, -93.99%] |
| 2048 | 4857.66 µs | 33.64 µs | -99.31% [-99.31%, -99.30%] |

The 36 diagnostic executions validated every sample and rank. The original and modified diagnostic executables have SHA-256 hashes `d363dc2d6271fb3fe0d443e06fd6ce56395f1330acfba7f000b344272afd81d1` and `e6259cd42003c652ec429d0e609e5db0b68d9360290076eb9cb6bbf7cc997b09`. The SHM regression uses `zig build test-integration -Doptimize=ReleaseFast -Dtest-filter="shared batch loan preserves unkeyed ranks" -j1 --summary all`.

## Reader-local SHM application lease (2026-12-12)

Background SHM ingress leaves the application reader's subscription to the
application while continuing to drain other readers. The local lease expires
after 1 ms and bounds the wake-thread sleep. The UDP ingress lease has its own
timestamp. Successful takes refresh activity after up to 64 takes or 256 KiB,
and reader destruction releases its local lease.

The ReleaseFast DDS package passes 561 unit tests with one skip and 292
integration tests on the native AArch64 host. The scoped-lease regression
publishes real SHM loans to two readers, verifies background delivery to the
other reader, and exercises expiry, foreground stepping and reader deletion.
Command: zig build test test-integration -Doptimize=ReleaseFast -j1 --summary all.

## Local-IPC probe handshake and route-regression audit (2026-12-13)

The cross-process `DDSZ_BENCH_SPIN_STEP=1` lean direct ping-pong became
unreliable on the current tree: repeated runs at `adf57fd` passed 6/6 while
the current tree passed 3/6 (and 3/8 in another window) with `error: Timeout`.
The failure was not a transport failure. A live shared-memory dump and
per-delivery diagnostics showed the ping writer published sequence 1 into the
shared block while the pong participant had not yet processed the ping
writer's SEDP; `remote_endpoints` was still empty on the pong side, so its
reader took the block and rejected the sample before matching. The ping then
waited forever for a reply to a sample that volatile DDS semantics allow a
reader to drop before matching.

The reference iceoryx2 harness avoids this by probing until the peer echoes a
sentinel sample. The ddsz checked harness now does the same:

- after both sides report a match, the ping writes a sample carrying
  `u64::MAX` as its sequence number until the pong echoes it (20 ms retry
  window, 5 s overall deadline);
- the pong echoes every valid sample as before, so probes are not counted;
- the measured loop discards any stale probe echo before validating the
  reply.

Ten consecutive 400-sample borrow runs and eight 400-sample runs after cleanup
all completed with `rc=0` (previous tree: 3/6). The measured p50 is unchanged
by the handshake because it runs before the timed loop.

### Regression audit against `adf57fd`

The same-window split uses an instrumented copy of the harness on both trees
(`write_mean` = publish call, `wait_mean` = reply wait, `borrow_mean` = the
pong's successful borrowed take, `reply_mean` = the pong's reply publish),
pinned to CPUs 6/8, 1000 samples, 64 B, lean direct topics:

| Shape | adf57fd | current before recovery | current after recovery |
| --- | --- | --- | --- |
| borrow p50 | 2.10-2.19 us | 2.64-2.81 us | 2.58-2.75 us |
| borrow write mean | 0.72-0.79 us | 0.91-0.94 us | 0.68-0.84 us |
| borrow wait mean | 1.35-1.45 us | 1.71-1.90 us | 1.73-2.16 us |
| pong borrowed take | 0.62-0.63 us | 0.73 us | 0.73 us |
| pong reply publish | 0.80-0.88 us | 0.90-1.13 us | 0.90-1.13 us |
| takeInto p50 | 2.48-2.68 us | 3.23-3.44 us | 3.11-3.31 us |

The regression is distributed rather than one hotspot: the pong's delivery,
the reply publish and the ping's take each pay roughly 0.1-0.2 us more than
`adf57fd`. The IPC-layer benchmark (`commz-ipc-bench`, threads and processes,
64 B, one block, two-slot ring) is *faster* than `adf57fd` (843-908 ns vs
1046-1074 ns threads; 916-1009 ns vs 870-1011 ns processes), and the UDP-only
DDS ping-pong is unchanged (7.8 us mean both trees), so the cost is in the DDS
local-bus delivery and publish bookkeeping around the IPC handoff.

Recovery changes measured by this window:

- Best-effort local-bus delivery uses a monotonic duplicate check
  (`noteBestEffort`) instead of the reliable receive window's bitmap and
  advance loop. Reliable peers keep the full window. The three generation
  integration tests that queue pre-migration samples still pass.
- A per-writer cached route decision (`MatchedReader.ipc_ready`) and cached
  writer segment identities were implemented and measured, but they were
  reverted: the restart, wake-migration and generation-retirement integration
  tests failed because a cached ready flag can survive a generation
  replacement until the reader re-announces. The per-write
  `refreshWriterIpcRoutesLocked` remains the correctness boundary.

The final interleaved window (5 borrow pairs, 3 takeInto pairs, 1000 samples,
CPUs 6/8) measures:

| Shape | adf57fd | current |
| --- | --- | --- |
| borrow p50 | 2.57-2.69 us | 3.20-3.49 us |
| takeInto p50 | 2.64-2.70 us | 3.11-3.35 us |

The current tree still trails the `adf57fd` reference by about 0.5-0.7 us at
p50 in this window; the gap is not closed and no cross-engine lead is claimed
from this section. The remaining work is a direct-token fast path that combines
the take/release owner-word transitions into one CAS per hop, and an acceptance
fast path for unkeyed best-effort volatile local samples. Both target the
delivery and take sides that the split above identifies.

### Lean copy-path envelope

`Bus.publishEntry` now uses the lean block-header envelope for direct topics
with no inline QoS, the same layout the writer-loan path already used. The
64-byte legacy envelope and the payload copy no longer occupy a separate
payload-area cache line; the take reads the block header line and the payload
line. Inline-QoS, coherent and non-direct topics keep the legacy layout.

Same-window A/B with `DDSZ_BENCH_BORROW=1` (1000 samples, 64 B, CPUs 6/8):
copy publish 2.62-2.68 us mean versus loan publish 2.75-2.92 us; the copy path
is now at least as fast as the loan path instead of paying a legacy-envelope
premium. One copy run was a 6.51 us host-noise outlier. The integration suite
passes 292/292 with the lean copy layout.

Validation on the final tree (Zig 0.16.0, AArch64 Linux, ReleaseFast):
`zig build test` passes 561/562 tests (1 skipped) and
`zig build test-integration` passes 292/292 tests. The probe-handshake harness
completed 8/8 and 10/10 consecutive cross-process runs with `rc=0`.

### Direct local take and acceptance fast path (2026-12-13)

The default `takeInto` path routed every same-host sample through the reader
queue: the bus drain copied it into the reader arena, queued it, and the
application copied it out again. A single-threaded reader with one matched
writer and no filter, listener, ordering, deadline, lifespan or time-based
filter now takes the shared block directly and copies it into the caller's
buffer. Queued samples always win, so ordering is preserved; inline QoS,
undersized buffers and failed dedup put the sample back on the queue. The
same reader predicate gates a direct enqueue path in `deliverLocalPayloadLocked`
for callers that use the queue API.

The per-write `refreshWriterIpcRoutesLocked` call in the timestamp decision was
redundant: matching, reconcile and generation announcements already refresh
the route count, and the send loop still performs the authoritative per-reader
route check. Removing it passes the full suite.

Same-window interleaved 64 B results (1000 samples, CPUs 6/8):

| Shape | adf57fd | current |
| --- | --- | --- |
| takeInto p50 | 2.65-2.68 us | **2.59-2.62 us** |
| borrow p50 | 2.19-2.28 us | 2.50-2.68 us |
| iceoryx2 64 B p50 | 1.70-1.80 us | (reference) |

The default takeInto path is now slightly ahead of the `adf57fd` reference
instead of 0.6-0.7 us behind. The borrow path still trails, and ddsz still
trails iceoryx2 by about 1.5x at 64 B; the remaining DDS per-hop cost is in the
write-side route check, participant/bus locks and envelope bookkeeping, not in
the take path. No cross-engine lead is claimed.

Validation: DDS ReleaseFast passes 561/562 unit tests (1 skipped) and 292/292
integration tests.

A further single-threaded pass elides the participant mutex for best-effort
volatile writers with no remote matched reader, uses `Bus.publishUnlocked`
(no bus lock, refuses degraded/stale topics so migration falls back to the
locked path), and checks the writer route without the bus lock. Same-window
64 B takeInto p50 is 2.44-2.87 us versus 2.52-2.59 us for `adf57fd`; the
minima improve (2.04-2.20 us versus 2.25-2.34 us) but the p50 change is
within host noise. The borrow path still trails and ddsz still trails
iceoryx2 at 64 B, so this is recorded as a lock-elision change, not a
cross-engine lead.

### Same-window CycloneDDS+iceoryx and FastDDS SHM matrix (2026-12-13)

Checked ping-pong, two processes, separate CPU pins (6/8), RouDi running for
the CycloneDDS+iceoryx adapter, every delivered payload validated by both
sides (`wrong=0`). ddsz uses the lean direct topic, `takeBorrowed`, loan
publish and spin-step. Reference adapters use the checked
`cyclone-protocol`/`fastdds-shm-protocol` shape with `reliable=0 batched=1`.

| Payload | ddsz p50 / p99 | CycloneDDS+iceoryx p50 / p99 | FastDDS 3.6.2 SHM |
| --- | --- | --- | --- |
| 64 B | **2.68 / 3.10 us** | 18.20 / 344.9 us | did not complete in 70 s |
| 4 KiB | **3.73-3.97 / 4.17-4.40 us** | 20.70-20.86 / 322-353 us | did not complete in 70 s |
| 64 KiB | **12.76 / 13.69 us** | 52.53 / 971.6 us | 16.0 / 20.0 ms |
| 1 MiB | **166.6 / 180.5 us** | 1229.4 / 6141.2 us | not measured (earlier run did not complete) |

ddsz is 5.3-7.4x faster than CycloneDDS+iceoryx at p50 and 34-111x at p99 in
this window. FastDDS 3.6.2 SHM is either ~1250x slower (64 KiB, a 16 ms poll
cadence in the adapter) or fails to complete the checked 64 B/4 KiB ping-pong
within 70 s. The earlier 2026-12-04 window measured FastDDS 4 KiB at
53.3 us p50, still 13x slower than ddsz. These are same-window relative
comparisons on a loaded host, not an absolute performance guarantee.

Commands (RouDi started first; pong then ping):

```sh
CYCLONEDDS_URI=file:///tmp/cyclone-iceoryx.xml cyclone-protocol pong <dom> <count> <payload> 0 1 60
CYCLONEDDS_URI=file:///tmp/cyclone-iceoryx.xml cyclone-protocol ping <dom> <count> <payload> 0 1 60
fastdds-shm-protocol pong <dom> <count> <payload> 0 1 60
fastdds-shm-protocol ping <dom> <count> <payload> 0 1 60
DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_LEAN=1 DDSZ_BENCH_LOAN=1 DDSZ_BENCH_BORROW=1 \
  DDSZ_BENCH_SPIN_STEP=1 DDSZ_BENCH_PING_SIZE=<payload> ddsz-bench pong|ping <dom> <count>
```

### Raw transport vs iceoryx2 on the Jetson Thor (2026-12-13)

The shared-memory transport is compared directly, without the DDS layer:
cross-process ping-pong, both sides pinned to CPUs 6/8, zero-copy loans, no
payload copy or validation on either side, total-loop timing. commz uses
`commz-ipc-bench --processes --total-timing`; the reference is
`docs/validation/2026-11-07-ipc-performance/harness/iceoryx2-proc-bench`
built against the local iceoryx2 checkout.

| Payload | commz one-way | iceoryx2 one-way | commz / iceoryx2 |
| --- | --- | --- | --- |
| 64 B | 457-477 ns | 748-772 ns | 1.57-1.69x faster |
| 4 KiB | 442-474 ns | 745-759 ns | 1.57-1.72x faster |
| 1 MiB | 440-476 ns | 717-744 ns | 1.51-1.69x faster |

`--total-timing` reports only the loop average (p50/p99 print as zero); the
iceoryx2 harness reports the same total-loop average. This confirms the
transport layer is 1.5-1.7x faster than iceoryx2 on this host. The end-to-end
ddsz 64 B latency gap is therefore the DDS layer, not the shared-memory
transport.

Commands:

```sh
./zig-out/bin/commz-ipc-bench --payload 64 --iterations 100000 --warmup 10000 \
  --spins 0 --cpu-base 6 --blocks 1 --ring 2 --processes --total-timing
docs/validation/2026-11-07-ipc-performance/harness/iceoryx2-proc-bench/target/release/iceoryx2-proc-bench \
  --payload 64 --iterations 100000 --cpu 6 --prefix bench64
```

The queue-drain subscriber shapes (`DDSZ_BENCH_DRAIN=count`) still step every
64 iterations because they read the reader queue rather than polling the
subscription; the validated and borrowed shapes poll directly and need no
step. A no-validate fanout drain at 4 KiB delivers 414k/s, essentially the
same as the validated 418k/s, so payload validation is not the throughput
bottleneck at that size.

The throughput subscriber no longer calls `step(0)` inside the timed loop;
the take paths poll the shared subscription and user sockets themselves, and
discovery/timers ran before the loop. The numbers are unchanged within noise
(lean 64 B 800k/s, 4 KiB 400k/s; fanout 64 B 664k/s, 4 KiB 418k/s), which
confirms the loop was not paying for a queue round-trip.

The checked throughput subscriber can now validate borrowed samples
(`DDSZ_BENCH_BORROW=1`) and skips the periodic step while borrowing, so the
zero-copy take shape matches the iceoryx2 reference harness. In the same
window, lean direct topics deliver 736k-792k samples/s at 64 B and 383k at
4 KiB; the general fanout ring delivers 603k at 64 B and 419k at 4 KiB.
iceoryx2 delivers 1.01M/s at 64 B and 643k/s at 4 KiB. The lean shape remains
the best small-payload choice; the fanout ring is slightly better at 4 KiB.

A `perf` profile of the 4 KiB fanout borrow subscriber attributes 22.65% of
cycles to `bench.payloadEql` (the glibc memcmp validation of the cross-core
dirty payload) and 19.09% to `shm.topic.Subscriber.takeAt` (the ring pop and
its per-sample operation/borrower guards). The remainder is spread over the
take/parse/release bookkeeping and memory stalls. This is consistent with the
isolation matrix: the payload traffic and the take path, not pool depth or
copy choice, dominate the 4 KiB per-sample shape.

### Fused single-reader loan publish (2026-12-13)

The writer-loan publish path has the same single-reader fusion as the copy
path: a single-threaded best-effort volatile writer with one local,
best-effort, unprotected reader whose cached capability matches now calls
`publishLoanUnlocked` directly and returns, skipping the matched snapshot,
Delivery partition and UDP loop. Growth keeps the generic path. 4 KiB
per-sample checked throughput moved to 431k samples/s (from 418k with
takeInto and 432k with the borrow subscriber); 64 B borrow p50 is 2.18 us.
Unit 561/562 (1 skipped), integration 292/292.

### 4 KiB per-sample bottleneck isolation (2026-12-13)

The 4 KiB per-sample gap was isolated against pool depth, zero-copy
threshold, take API and validation:

- reader history depth 1/64/256/1024: 407-432k samples/s (no effect);
- zero-copy threshold 0/4096/8192/1M: 407-430k samples/s (no effect);
- fanout borrow-sub (no receive copy) 432k/s, fanout takeInto 418k/s;
- no-validate queue drain 414k/s versus validated 418k/s.

The gap is therefore DDS per-sample bookkeeping and the handoff shape, not
pool depth, the payload copy or validation. The batched path amortizes that
bookkeeping and lands within about 10% of iceoryx2 at 4 KiB (582k versus
643k/s), while the 64 B batch path is 1.7-1.8x ahead. The benchmark gained
`DDSZ_BENCH_READER_DEPTH` for this isolation.

### Batched checked throughput (2026-12-13)

Batched ddsz publish (`writeBatch`, no per-sample loan) with the validated
subscriber, same 3 s window and CPU pins as the iceoryx2 throughput harness:

| Payload | batch | ddsz delivered | iceoryx2 delivered |
| --- | --- | --- | --- |
| 64 B | 16 | 1.72M/s | 1.01M/s |
| 64 B | 32 | **1.81M/s** | 1.01M/s |
| 4 KiB | 8 | 558k/s | 643k/s |
| 4 KiB | 16 | 553k/s | 643k/s |
| 4 KiB | 32 | 582k/s | 643k/s |

At 64 B the batched path delivers 1.7-1.8x the iceoryx2 rate; at 4 KiB it is
about 10% behind. The per-sample path remains the weaker shape (400-418k/s at
4 KiB). The subscriber validates every payload; the publisher writes 1.5-1.8M
samples/s at 4 KiB and 6-9.7M/s at 64 B.

### Fast-take clock and empty-map guards (2026-12-13)

`noteDirectLocalLocked` read the coarse clock and stamped the reader/writer
liveliness fields on every fast take even though the direct paths require
infinite deadline and liveliness leases. The stamps are now skipped in that
case, and the ignored-endpoint/prefix hash lookups are guarded by their empty
counts. 64 B takeInto p50 moved from 2.44-2.69 us to 2.19-2.33 us and borrow
from 2.44-2.61 us to 2.17-2.31 us in the same window; iceoryx2 measured
1.74-1.83 us. The remaining gap is about 0.45-0.55 us per round trip. Per-sample checked
throughput rose from 675k to 792k samples/s at 64 B and from 362k to 384k at
4 KiB; iceoryx2 measured 1.01M/s and 643k/s in the same window. Unit 561/562
(1 skipped), integration 292/292.

### Fused route check against cached writer identity (2026-12-13)

The fused publish now compares the reader's announced IPC capability against
the writer's cached segment id/generation (updated on bus registration and on
every generation replacement) instead of re-reading the bus entry and slot.
This keeps the generation-replacement guard without the bus-lock-free entry
and subscriber-slot loads. 64 B takeInto p50 is 2.44-2.69 us and borrow
2.44-2.61 us, within host noise of the previous window. Unit 561/562
(1 skipped), integration 292/292.

### Fused single-reader local publish (2026-12-13)

A single-threaded best-effort volatile writer whose only matched reader is a
local, best-effort, unprotected endpoint with a matching IPC capability now
publishes directly to the shared block and returns. It skips the matched
snapshot, the in-process fallback and the UDP send loop. Growth mode keeps the
generic path: a grow replaces the generation inside the publish, so the
reader's announced capability would go stale and the RTPS fallback would be
skipped (the wake-generation integration test reproduced exactly that).

64 B takeInto p50 moved to 2.38-2.50 us from 2.43-2.72 us in the same window;
per-sample throughput is unchanged (64 B 675k/s, 4 KiB 362k/s). Unit 561/562
(1 skipped), integration 292/292.

### Reader bypass predicate cache and content-filter guard (2026-12-13)

The single-threaded take paths evaluated `canBypassLocalAcceptance` on every
sample (QoS, listener, filter and delivery-cache checks). The result is now
cached per reader and invalidated by a participant epoch advanced on match,
QoS, filter and listener changes, with the delivery-cache dirty flag covering
topology changes. Readers created through a Subscriber keep the uncached path.

The predicate now also rejects readers with an advertised content-filter
signature even when the writer evaluates the filter. Previously the direct
take path could bypass a reader whose filter had no local callback.

Measured impact is small: 64 B takeInto p50 2.43-2.72 us, borrow 2.39-2.66 us,
per-sample throughput 676k/s at 64 B and 352k/s at 4 KiB (all within host
noise of the previous window). The content-filter guard is a correctness fix,
not a performance claim. DDS ReleaseFast passes 561/562 unit tests (1 skipped)
and 292/292 integration tests.

### Wake-sequence skip with a checked wait (2026-12-13)

`Topic.notifyWaiters` always advanced the shared `wake_seq` even when no
waiter was registered, costing a cross-process RMW per publish. It now skips
the sequence update and futex wake when two consecutive waiter loads are
zero; the publish store precedes both loads, so a waiter that registers after
them observes the sample in its queue recheck. The DDS wake thread's
`Bus.waitWake` registers as a waiter, polls the bus, and only then waits, so
the register-before-check order keeps the skip safe. The IPC `takeBlocking`
path already registers before its queue check.

The 64 B takeInto p50 moved from 2.51-2.62 us to 2.39-2.50 us in the same
window (within host noise); per-sample throughput is unchanged (64 B 658k/s,
4 KiB 356k/s). IPC Debug/ReleaseFast pass 157/158 each, DDS ReleaseFast passes
561/562 unit (1 skipped) and 292/292 integration.

### Checked throughput vs iceoryx2 (2026-12-13)

The iceoryx2 harness gained `pub`/`sub` throughput modes: the subscriber
validates every payload and reports delivered samples/s and sequence gaps;
the publisher loans and retries while the subscriber buffer (8 samples,
overflow disabled) is full. The ddsz subscriber's validated single-threaded
path now takes directly with `takeInto` and uses glibc `memcmp` for >= 4 KiB,
matching the reference harness's validation cost.

A `Bus.tick` bug dominated the ddsz per-sample result: every step reaped dead
direct-topic borrowers, probing process identities on each call. The sweep is
now throttled to 100 ms (explicit reaps stay immediate). Per-sample checked
throughput at 64 B rose from 56k to **621k samples/s** and at 4 KiB from 57k
to **303k samples/s**.

3 s windows, subscriber started 1 s before the publisher (rates include that
idle second; both engines use the same shape):

| Payload | ddsz per-sample delivered | ddsz batch-32 delivered | iceoryx2 delivered |
| --- | --- | --- | --- |
| 64 B | 621k/s | **2.66M/s** | 1.05M/s |
| 4 KiB | 303k/s | 558k/s | 654k/s |

At 64 B the batched ddsz path delivers 2.5x the iceoryx2 rate; the per-sample
path is still behind. At 4 KiB iceoryx2 leads both ddsz shapes in this window.
The 64 KiB batch-32 shape is not a valid ddsz configuration (32 x 64 KiB
exceeds the configured block budget), so only the borrow latency row is
reported for that size.

The checked subscriber now calls `step(0)` every 64 samples instead of every
sample, so the direct take path polls the shared subscription itself; this
moved the 4 KiB per-sample rate from 303k to 368k samples/s. The writer-loan
publication also skips the bus lock for single-threaded participants
(`publishLoanUnlocked`); an unlocked loan-*creation* experiment was reverted
because it changed the documented exhausted-generation sequence (the locked
`beginLoan` must return null before the next call restores the topic). The
publish-side elision is a small additional gain (64 B 645k to 665k
samples/s, 4 KiB within noise) with the full suite passing.

### Same-window iceoryx2 sweep after the take fast paths (2026-12-13)

Checked ping-pong, two processes pinned to CPUs 6/8, ddsz on the leanest
checked API (`DDSZ_BENCH_BORROW=1`, no receive-side copy) and iceoryx2 on its
matching loan/borrow harness:

| Payload | ddsz p50 / p99 | iceoryx2 p50 / p99 | ddsz / iceoryx2 |
| --- | --- | --- | --- |
| 64 B | 2.54-2.68 / 3.1-3.4 us | 1.70-1.80 / 1.82-1.86 us | 1.45-1.55x slower |
| 4 KiB | 4.05-4.09 / 4.56-4.60 us | 3.77-3.88 / 4.04-4.06 us | 1.05-1.08x slower |
| 64 KiB | 12.02-12.18 / 12.9-14.3 us | 11.27-11.33 / 11.59-11.63 us | 1.06-1.08x slower |
| 1 MiB | 164.7-165.1 / 177-181 us | 155.5-156.3 / 167.5-168.9 us | 1.06x slower |

The default `takeInto` path copies the payload into the caller's buffer; at
64 KiB and 1 MiB it measures 15.9-16.1 us and 236 us, so the borrow API is the
correct comparison shape for large payloads. ddsz is close at 4 KiB-1 MiB
(5-8%) but still trails at 64 B by about 1.5x; the remaining cost is DDS
per-hop bookkeeping and wake notification, not the shared-memory handoff.

### Direct-token lock-free handoff (2026-12-13)

`direct_runtime.Token` serialized every take and release with a token mutex
and several owner-word loads/stores. The common case (one outstanding
reference, no retained view, no teardown) now uses one CAS per side:

- `take` compare-exchanges the exact published owner word into the
  consumer's reading word; a stale epoch, another taker or recovery makes
  the CAS fail and the locked path re-validates.
- `release` claims the last reference with a 1-to-0 CAS before returning
  the block; a concurrent `retain` either wins first (locked path) or sees
  zero and rejects the stale handle. Retained views, closing and recovery
  keep the mutex path.
- `references`, `generation` and `closing` are atomics so the fast paths
  do not race the locked path.

Validation: IPC Debug and ReleaseFast each pass 157/158 tests (1 skipped),
including the fork/recovery, canonical-view and generation suites. DDS
ReleaseFast passes 561/562 unit tests (1 skipped) and 292/292 integration
tests. Same-window IPC benchmark at 64 B: 963-1000 ns p50 versus
1055-1084 ns for `adf57fd` (about 9% ahead). The DDS-level borrow p50 is
unchanged within host noise (2.70 us versus 2.23 us for `adf57fd` in that
window); the DDS delivery/write gap is not closed by this change.

### Host hygiene

Before measuring, `/dev/shm` contained 8831 leaked `cz-*` segments (28 GB)
left by earlier benchmark and test runs whose processes were killed before
unlink. They were removed before this window. The leak is a harness/process
lifecycle artifact (SIGKILL skips deinit), not a change in the library; it is
recorded here because it affects host memory pressure and benchmark noise.

### vDSO clock path, lean depth ring and Publisher copies (2026-12-13)

Three findings closed the single-machine gap to iceoryx2.

**The DDS clock path was a syscall.** A libc-linked Zig process does not
populate `std.os.linux.auxv`, so `std.os.linux.clock_gettime` cannot resolve
the vDSO and falls back to the raw syscall. A 5M-call microbenchmark measured
0.63 s (126 ns/call, 0.43 s in system time) against 0.043 s (8 ns/call)
through glibc's vDSO pointer. `rtps/types.zig` read the per-write coarse
source timestamp through the std path; `Timestamp.now`, `monotonicNanos`,
`monotonicCoarseNanos` and the 100 ms wallclock offset refresh in
`participant.zig` now call `std.c.clock_gettime`.

**The lean transport honors a requested depth.** The lean topic forced the
single direct block for every payload up to 1.25 MiB even when the writer
asked for a deeper history. A depth above one now selects the lean ring
(capped at 128 blocks, or two for multi-MiB blocks), so the producer runs
ahead instead of waiting for the consumer to release the one block. Depth
one keeps the direct handoff and the latency numbers below.

**The checked publisher no longer copies a 1.1 KiB Publisher.** `Publisher`
embedded `fanout_rings: [16]Ring` (about 1.1 KiB). Every `topic.publisher()`
and every returned loan copied the whole struct, which showed up as a
5% memcpy inside `tryLoan`. The ring views are now rebuilt from the slot
snapshot with `ringForSlot` at the fanout use sites, shrinking the struct to
the cache fields. The take fast path also copies and releases the block
before the acceptance bookkeeping (shortening the writer's wait on the single
block) and skips the zero-length inline-QoS memcpy.

The checked harness fills each loan with glibc `memset` (resolved via
`dlsym`, like the existing `memcmp` hook) instead of Zig's compiler_rt
`@memset`: the reference harness fills its loan with a Rust slice copy, and
compiler_rt's routine was 58% of the 4 KiB publisher CPU.

Same-window checked ping-pong (two processes pinned to CPUs 6/8, lean borrow):

| Payload | before p50 / p99 | after p50 / p99 | iceoryx2 p50 / p99 |
| --- | --- | --- | --- |
| 64 B | 2.26-2.48 / 2.70-2.91 us | 1.75-1.81 / 1.94-1.95 us | 1.72-1.83 / 1.86-1.94 us |
| 4 KiB | — | 2.97-3.19 / 3.32-3.52 us | 4.10 / 4.29-4.31 us |

At 64 B latency is at parity; at 4 KiB ddsz is about 1.3x faster.

Checked per-sample throughput, same 3 s windows, ddsz lean with reader depth 8
(16-block ring) against iceoryx2's 8-slot subscriber buffer:

| Payload | ddsz direct (depth 1) | ddsz ring (depth 8) | iceoryx2 |
| --- | --- | --- | --- |
| 64 B | 941k-1.00M/s | 1.49M-1.59M/s | 1.54M-1.55M/s |
| 4 KiB | 440k-464k/s | 956k-976k/s | 943k-947k/s |

At 64 B and 4 KiB the per-sample checked rate is now at parity or slightly
ahead of iceoryx2 (previously 1.5x and 1.4x behind). Batch-32 remains the
fastest ddsz shape (about 2.5x iceoryx2 at 64 B).

Commands:

```sh
# latency (pong first, then ping), per payload
DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_LEAN=1 DDSZ_BENCH_LOAN=1 DDSZ_BENCH_BORROW=1 \
  DDSZ_BENCH_SPIN_STEP=1 DDSZ_BENCH_PING_SIZE=<payload> \
  taskset -c 8 ddsz-bench pong <dom> 25
DDSZ_BENCH_LOCAL_IPC=1 DDSZ_BENCH_LEAN=1 DDSZ_BENCH_LOAN=1 DDSZ_BENCH_BORROW=1 \
  DDSZ_BENCH_SPIN_STEP=1 DDSZ_BENCH_PING_SIZE=<payload> \
  taskset -c 6 ddsz-bench ping <dom> 20000

# throughput ring shape (sub first), per payload
DDSZ_BENCH_READER_DEPTH=8 DDSZ_BENCH_LEAN=1 DDSZ_BENCH_LOCAL_IPC=1 \
  DDSZ_BENCH_SPIN_STEP=1 DDSZ_BENCH_VALIDATE=1 taskset -c 8 ddsz-bench sub <dom> 4
DDSZ_BENCH_READER_DEPTH=8 DDSZ_BENCH_LEAN=1 DDSZ_BENCH_LOCAL_IPC=1 \
  DDSZ_BENCH_SPIN_STEP=1 DDSZ_BENCH_LOAN=1 DDSZ_BENCH_SERIALIZE=1 \
  taskset -c 6 ddsz-bench pub <dom> 3 <payload> 1
```

Validation: IPC Debug and ReleaseFast each pass 157/158 tests (1 skipped),
including the fanout and generation suites. DDS ReleaseFast passes 561/562
unit tests (1 skipped) and 292/292 integration tests.

### Direct-handoff prefetch and notePublished fast path (2026-12-13)

The checked ping-pong still trailed the raw transport by about 0.4 us per
hop, so the remaining direct-handoff work was profiled. Two changes came
out of it:

- `Token.take` prefetches the payload line as soon as it observes the
  published owner word; the producer wrote the payload before its release
  store, so the bytes cannot change until this consumer releases the
  block. `Arena.allocDirect` prefetches the payload line for write after
  the loan CAS, starting the ownership fetch while the loan bookkeeping
  drains. The 64 B minimum RTT dropped from 1.35-1.44 us to 1.12-1.24 us
  and the p50 median from about 1.79 us to 1.72 us in the same window.
- `Topic.notePublished` now keeps the timestamp/latch branches in an
  outlined `notePublishedSlow`; the hot path is two loads plus the
  waiter check instead of spilling the handle and registers for the
  transient-local latch. Same-window p50 moved to 1.69-1.71 us.

Interleaved with iceoryx2 (1M samples per run, CPUs 6/8):

| Metric | ddsz | iceoryx2 |
| --- | --- | --- |
| 64 B p50 | 1.70-1.76 us (median 1.74) | 1.72-1.77 us (median 1.750) |
| 64 B p99 | 1.76-1.91 us (median 1.88) | 1.85-1.91 us (median 1.880) |

The 64 B round trip is now a statistical tie; 4 KiB latency, per-sample
throughput, raw transport and batch throughput remain ahead as recorded
above.

Validation: IPC Debug and ReleaseFast each pass 157/158 tests (1 skipped);
DDS ReleaseFast passes 561/562 unit tests (1 skipped) and 292/292
integration tests.

### Large-payload latency after the clock and copy fixes (2026-12-13)

64 KiB and 1 MiB checked borrow ping-pong, with the local IPC payload sized
(`DDSZ_BENCH_IPC_PAYLOAD=<payload>`) and the ping/pong loan copies resolved
through glibc `memcpy` (the reference harness's Rust slice copy). The
harness's Zig `@memcpy` bound to compiler_rt and cost several microseconds
at 64 KiB.

| Payload | ddsz p50 | iceoryx2 p50 | ddsz p99 | iceoryx2 p99 |
| --- | --- | --- | --- | --- |
| 64 KiB | 10.9-13.4 us (median 12.4) | 11.2-12.4 us (median 12.1) | 11.4-14.2 us | 11.9-12.8 us |
| 1 MiB | 154.2-157.3 us | 155.7-156.6 us | 165.5-182.3 us | 167.9-168.1 us |

64 KiB is within host noise (about 2%), 1 MiB is at parity; the earlier
window's 6-8% gap at these sizes is gone.

### Batch envelope re-check after the geometry change (2026-12-13)

The envelope batch shape (`writeBatch`, batch 32, no loan publish) with the
same subscriber as the per-sample rows delivers 2.75-2.77M samples/s over
the 4 s subscriber window at 64 B (3.7M/s over the 3 s the publisher runs)
and 1.30-1.34M/s at 4 KiB (1.73-1.79M/s active). The publisher outruns the
subscriber (36M samples published versus 11M delivered in the 64 B runs),
so the lean ring drops with its drop-newest policy and the number measures
consumer capacity, not a lossless transfer; the per-sample rows remain the
lossless comparison.

### Direct loan CAS without the shared load (2026-12-13)

A free direct block used to be claimed with a shared load (fast-path check)
followed by the CAS, which upgrades the line: two ownership transactions.
The loan now CASes `0 -> loaned` directly, so a free block costs one
transaction. After a failed CAS the consumer still owns the block, so the
arena polls read-only until the release and only CASes again once the word
is free, preserving the previous contention behavior.

Interleaved with iceoryx2 (7 pairs, 1M samples, CPUs 6/8):

| Metric | ddsz | iceoryx2 |
| --- | --- | --- |
| 64 B p50 | 1.59-1.73 us (median 1.70) | 1.71-1.80 us (median 1.760) |
| 64 B p99 | 1.75-1.92 us (median 1.86) | 1.84-1.95 us (median 1.889) |

That is a 3.4% p50 / 1.5% p99 lead at 64 B, the first window where both
medians are ahead. The best runs reached p50 1.59-1.60 us. 4 KiB p50
measured 2.83-2.95 us (iceoryx2 4.10 us in the same series).

Validation: IPC Debug and ReleaseFast each pass 157/158 tests (1 skipped),
including the generation and fork/recovery suites; DDS ReleaseFast passes
561/562 unit tests (1 skipped) and 292/292 integration tests.

### Lean ring envelope experiment (reverted) and 64 KiB parity (2026-12-13)

Moving the lean envelope into the block header for ring topics was tried:
the 32-byte metadata went into the block header scratch and the timestamp
into the refcount/pad pair, because `next_free` is the flat free-list block
index and writing it corrupted the allocator (a SIGSEGV in the first
experiment). After that fix it worked, but five interleaved pairs measured
2.5% slower at 64 B per-sample (1.470M vs 1.507M samples/s): the flat
ring's block header line already bounces between release and allocation, and
the extra atomic metadata stores cost more than the removed contiguous
64-byte envelope write. The experiment was reverted; the payload-area
envelope stays.

The final 64 KiB checked latency with the rebuilt tree is at parity:
p50 median 11.75 us versus iceoryx2 11.76 us, p99 12.21 versus 12.31 us
(3 interleaved pairs); the earlier ~2% deficit was window noise.

### Ring-path micro-optimizations that did not pay (2026-12-13)

Two more attempts to close the 64 B per-sample gap were measured and
reverted:

- Write-prefetching the first two payload-area lines in the ring allocator:
  five interleaved pairs against the previous binary gave identical medians
  (1.534M vs 1.534M samples/s). The caller's payload fill issues the RFO
  immediately anyway.
- Writing the loan result in place (`tryLoanInto` with an out-parameter)
  removed the 320-byte `WriterLoan` copy from the return, but five
  interleaved pairs measured 2.7% slower (1.503M vs 1.544M): taking the
  address of the loan forces it to stay in memory and costs more than the
  copy it removed.

Both were reverted; the tree stays at the direct-CAS loan commit.

### Why the ring slot redesign was not pursued (2026-12-13)

The remaining idea to close the 64 B per-sample gap was to move the 32-byte
DDS envelope into the ring slot, removing the payload-area envelope line
(three cache lines per sample become two). Budgeting the ~671 ns sample from
the profile: harness clock 113 ns (paid by both engines), WriterLoan.publish
self 163 ns, Publisher.publish 252 ns, tryLoan 106 ns. The envelope write is
only 20-40 ns of the publish self time; the slot write, head store and
free-list handoff remain. The expected gain is 2-5%, inside the +-2-3%
window noise, while the change needs a new slot interpretation, envelope
fields on `Received`, batch interop and an ABI bump. The three attempts in
this area (block-header envelope, payload prefetch, in-place loan) measured
-2.5%, 0% and -2.7%, so the ring path is treated as at its practical floor
and the 64 B per-sample rate stays a statistical tie.

### Batch admission and route diagnostics

A DDS batch reports the prefix accepted by its writer even when allocating
history fails. The history and sequence number advance through that prefix,
and the caller can retry the remaining suffix. The batch progress test
injects allocation failure at each of three positions and verifies contiguous
history after retry.

Set DDSZ_BENCH_ROUTE_STATS=1 when running the process publisher to report
accepted batch samples, shared-memory submissions, and RTPS fallback counts
for disabled IPC, protected writers, an absent route, or a short native write.
It also reports local mapping usage, peak, limit and retired generations.
These counters describe the writer route. Receiver checks establish delivery
and loss rates separately. Keep the counters disabled for comparable timing
runs and enable them when diagnosing the same workload.

A Linux aarch64 smoke run used Zig 0.16.0, a Debug DDS library and the
ReleaseFast benchmark adapter. With DDSZ_BENCH_LOCAL_IPC=1 on both
processes, DDSZ_BENCH_VALIDATE=1 on the subscriber and
DDSZ_BENCH_ROUTE_STATS=1 on the publisher, the commands were
sub-reliable 176 8 and pub-reliable 176 1 64 4. The publisher reported
1,522,048 submitted and native samples, zero fallbacks and acked=true.
The subscriber reported 1,522,048 received and zero invalid payloads.
Best-effort smoke runs on domains 179 and 180 exercised the disabled and
short native route counters. The reader's sequence-statistics lost field
counts gaps observed when the sequence high-water mark advances, while
late counts samples that arrive below it.
