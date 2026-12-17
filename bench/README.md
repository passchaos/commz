# IPC benchmark

`ipc_bench.zig` measures a two-thread local IPC ping-pong over two commz
topics. It is intended to be a shape-compatible comparison with iceoryx2's
publish-subscribe benchmark.

## Setup

- Two threads pinned to CPUs 2 and 4 by default (`--cpu-base` changes this).
  Every requested CPU must exist and be allowed by the current cpuset; a
  failed affinity operation terminates the benchmark with an error.
- Two topics: `bench/request` and `bench/reply`.
- Single-producer/single-consumer, one block per topic, statistics counters
  disabled, zero-copy payload (no `memcpy`).
- The topic is eligible for the **direct single-block handoff**: the block
  header state is the queue, so the ring is not touched on the hot path.
- The consumer uses `takeSpinBlocking`; an active peer keeps the hot path
  syscall-free.
- Round-trip latency is measured per requester iteration; one-way latency is
  round-trip / 2. `--total-timing` instead times the whole measured loop and
  divides by the iteration count, matching iceoryx2's benchmark methodology.
- `zig build bench` builds both the benchmark and the `commz` module in
  `ReleaseFast`. This matters: an earlier build reused the CLI optimize mode
  for the library, so a plain `zig build bench` silently measured a Debug
  library and inflated every ring number.

Run:

```sh
zig build bench
# or a single case:
./zig-out/bin/commz-ipc-bench --payload 64 --iterations 2000000 --warmup 10000
```

Options:

- `--payload <bytes>`: run one payload size (default: all cases).
- `--iterations <n>`: measured iterations.
- `--warmup <n>`: warmup iterations.
- `--spins <ns>`: spin duration before falling back to blocking wait.
- Latency quantiles use per-mille ranks: p50 = 500/1000, p99 = 990/1000,
  p999 = 999/1000. Verify the calculation with `zig test bench/latency.zig`.
- `--inline <bytes>`: inline payload threshold (default 0, block-backed;
  `--inline 32` exercises the inline path).
- `--batch <n>`: override the batch size for throughput/MPMC/process-throughput
  (default: 64 for SPSC/process up to 64 KiB and 32 above; MPMC uses 128 up to
  64 KiB and 32 above; clamped to 128).
- `--cpu-base <n>`: pin the requester/producer to `n` and the
  responder/consumer to `n + 2` (default 2).
- `--blocks <n>`: block count for latency topics (default 1, which selects the
  direct handoff; use 8 for the general ring path).
- `--ring <n>`: ring capacity for latency topics (default 8).
- `--stats`: enable the free/published counters for latency topics.
- `--trusted-local`: opt into the same-process trust mode that skips the flat
  SPSC generation check until the segment is marked shared. Measured neutral in
  `ReleaseFast`; use it only when no peer can forge handles.
- `--total-timing`: measure the whole loop and divide, instead of timing each
  round trip with two clock reads.
- `--exact-blocks`: use exact 64-byte-aligned block sizes instead of
  power-of-two sizes. Large payloads use roughly half the segment memory; the
  arena's reciprocal block index keeps validation division-free, so latency is
  neutral (4 KiB 243 vs 243 ns, 1 MiB 238 vs 237 ns in an interleaved A/B).
- `--fanout <n>`: run one publisher and `n` fan-out subscribers; the publisher
  waits until every subscriber has taken and released each sample, so the
  reported latency is a full publish-to-all round trip. Use a longer `--spins`
  (for example `--spins 5000000`) so subscribers stay in the spin path.
- `--fanout-throughput`: run one publisher and `n` fan-out subscribers in
  delivered-throughput mode. `--fanout <n>` sets the subscriber count
  (default 2); `--batch <n>` sets the batch size (default 64, clamped to 128).
  The publisher uses `loanBatchSized` + `publishBatch`; compact per-subscriber
  rings push a whole batch with one head store per subscriber. Defaults are
  1024 blocks and a 1024-slot ring unless `--blocks`/`--ring` override them.
- `--throughput`: run the one-producer/one-consumer throughput benchmark.
- `--process-throughput`: run the cross-process throughput benchmark (child
  producer, parent consumer).
- `--processes`: run the ping-pong across a fork + `SCM_RIGHTS` boundary.
- `--rpc`: run the minimal local RPC request/reply benchmark (zero-copy view).
- `--rpc-loan`: use `loanRequest` + zero-copy reply view (no request copy).
- `--rpc-copy`: use the copying `call` path for comparison.
- `--rpc-seq`: serve requests inline on the client thread to measure the RPC
  machinery without cross-core handoff.

## iceoryx2 reference

The iceoryx2 checkout used for comparison is `/home/passchaos/Work/iceoryx2`.

```sh
cd /home/passchaos/Work/iceoryx2
cargo build --release -p benchmark-publish-subscribe
./target/release/benchmark-publish-subscribe \
  --bench-ipc --payload-size 64 --iterations 2000000 \
  --cpu-core-participant-1 2 --cpu-core-participant-2 4
```

iceoryx2 reports one-way latency (`time / (iterations * 2)`).

## Ping-pong results (2026-11-08, direct handoff)

Host: Intel Core i9-13900K, 32 logical CPUs, `powersave` governor, ~3.6 GHz.
Same CPU pinning (4/6) for both implementations. The host was shared with other
builds during the run, so the table reports the best and median of three runs.

| Payload | commz best p50 | commz median p50 | iceoryx2 ipc | iceoryx2 threadsafe |
| --- | --- | --- | --- | --- |
| 1 B | 93 ns | 114 ns | 297 ns | 326 ns |
| 64 B | 93 ns | 114 ns | 273 ns | 389 ns |
| 4 KiB | 93 ns | 114 ns | 296 ns | 316 ns |
| 1 MiB | 88 ns | 96 ns | 298 ns | 334 ns |

Before the direct handoff, the block-backed cases were ~236-241 ns one-way.
On the same CPUs, commz's 64 B p50 is ~2.4-2.9x lower than iceoryx2's ipc
service (114 vs 273 ns median, 93 vs 273 ns best); the one-line handoff is the
dominant change.

Raw output: `docs/validation/2026-11-07-ipc-performance/raw-direct-handoff.txt`.

### Fair same-host comparison (2026-11-08, corrected)

Re-run with a `ReleaseFast` commz module and `--total-timing` (the same
total-loop convention as iceoryx2), same CPUs 2/4, five alternating rounds per
shape, host load 5-8. The earlier version of this table measured a Debug
library and per-iteration clock reads; those numbers are superseded.

Pub/sub one-way latency (ns, medians):

| Payload | commz direct | commz ring8 | ring8+stats | commz proc | iceoryx2 ipc | iceoryx2 local | iceoryx2 proc |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 B | **68** | **244** | 251 | **244** | 303 | 275 | 352 |
| 64 B | **69** | **241** | 247 | **249** | 309 | 278 | 354 |
| 4 KiB | **77** | **240** | 264 | **246** | 295 | 270 | 360 |
| 1 MiB | **90** | **246** | 246 | **255** | 302 | 280 | 362 |

Ratios (iceoryx2 / commz): ring8 is 1.23-1.28x faster than `ipc`, 1.12-1.15x
faster than `local`, and 1.42-1.46x faster than the cross-process harness.
The direct path is 3.4-4.5x faster than `ipc`. `track_stats` costs 0-10% on
the ring; `--trusted-local` is within noise of the validated ring.

RPC 64 B one-way (ns):

| Path | commz | iceoryx2 | ratio |
| --- | --- | --- | --- |
| direct + loan/reply view | **165** | 400 (ipc) | 2.4x faster |
| ring + loan/reply view | **346** | 400 (ipc) | 1.2x faster |
| copying client | **246** | 400 (ipc) | 1.6x faster |

iceoryx2's request-response benchmark sends a zero-size request and a
zero-copy response, so its 400 ns is a floor; the zero-copy commz `--rpc-loan`
path is the fair analog. commz's batched throughput (137 M messages/s
in-process, 13.8 M/s cross-process single-sample) remains a separate strength.
iceoryx2 still offers dynamic ports, multiple endpoints, history/QoS and
service management that the fixed SPSC benchmark does not exercise.

Full methodology, CPU data, cross-process harness and caveats:
`docs/validation/2026-11-07-ipc-performance/iceoryx2-fair-comparison.md`.
Raw output: `raw-fair-matrix-2026-11-08.txt`,
`raw-fair-rpc-2026-11-08.txt`, `raw-fair-throughput-2026-11-08.txt`,
`raw-fair-cpu-2026-11-08.txt`, `raw-fair-idle-cpu-2026-11-08.txt`, and
`harness/iceoryx2-proc-bench/`.

### Inline path

Inline storage (payload <= 32 B in the ring slot) remains available for
non-direct topics. Direct topics ignore `inline_max_bytes` because the block
handoff is cheaper than the ring inline path. For throughput, block-backed
wins even at 1 B (~94 M/s vs ~28 M/s with the batched inline path), so the
benchmark defaults to `--inline 0`; inline remains useful when the caller
wants to avoid block allocation in a non-direct topic.

### Direct handoff eligibility

`Topic.create` selects it when the topic is `spsc`, `block_count == 1`,
`history = keep_all`, `overflow = block`, volatile durability and no lifespan.
The public API is unchanged; `Topic.direct` reports whether it is active.

## Multi-process ping-pong

```sh
./zig-out/bin/commz-ipc-bench --processes --payload 64 \
  --iterations 500000 --warmup 1000
```

| Payload | before one-way avg | after one-way (best / median of 3) |
| --- | --- | --- |
| 1 B | 228 ns | 88 / 119 ns |
| 64 B | 225 ns | 99 / 122 ns |
| 4 KiB | 214 ns | 96 / 123 ns |
| 1 MiB | 201 ns | 97 / 98 ns |

The parent creates the segments and offers them over a Unix socket with
`SCM_RIGHTS`; the child attaches and echoes. Both sides use `takeSpinBlocking`,
and the child inherits the direct flag from the segment header.

## Throughput

```sh
./zig-out/bin/commz-ipc-bench --throughput --payload 64 --iterations 2000000
```

| Payload | messages/s (best / median of 3) | logical payload throughput |
| --- | --- | --- |
| 1 B | 161.9 / 158.1 M/s | block-backed (fastest); `--inline 32` gives ~28 M/s |
| 64 B | 160.3 / 157.9 M/s | ~9.6 GiB/s best |
| 4 KiB | 162.5 / 155.5 M/s | ~620 GiB/s best |
| 1 MiB | 127.6 / 118.6 M/s | zero-copy handoff (logical bytes, not memory bandwidth) |

These are alternating A/B medians from
`raw-generation-array-ab-2026-11-08.txt` on a shared host; the 4 KiB and 1 MiB
rows gained ~90% and ~38% from the contiguous flat generation array. Cross
process medians were ~156 / 161.4 / 154.8 / 105.2 M/s for 1 B / 64 B / 4 KiB /
1 MiB. A matrix run in the same session hit a load spike and is not used for
absolute numbers.

The throughput default batch is 64 for payloads up to 64 KiB (32 above). The
per-batch cost is dominated by cross-core transfers of the free-list and ring
indices, so 64 amortizes it better than 32; the 256-block 1 MiB ring prefers
32. `--batch` overrides up to 128. `free_lock` sits on the consumer-owned
ring-tail cache line, and the consumer push no longer loads the producer-owned
`free_head` guard; the producer clamps an over-full free list when it pops. The
A/B evidence is in
`docs/validation/2026-11-07-ipc-performance/free-lock-placement.md`.

Compact rings also use a fused take path: `takeCompactBatch` reads each handle
from the ring slot and builds the `Received` in one loop, skipping the
intermediate handle/timestamp arrays of the generic pop-then-convert path. Flat
SPSC topics now use it for 4-64 KiB too, because the generation array made
block-header prefetching unnecessary. Alternating A/B: 1 B +12.0%, 64 B +9.6%,
1 MiB +10.7% in-process and +10.3% / +10.0% / +3.4% cross-process for the
fusion alone. See `docs/validation/2026-11-07-ipc-performance/take-fusion.md`.

Flat SPSC generations live in a contiguous `u32` array after the data region
(`SegmentHeader.generation_offset`, ABI minor 10). Validation and release touch
a few array cache lines instead of one 64-byte block header per large block.
Alternating A/B: 4 KiB +89.5% in-process and +85.6% cross-process, 1 MiB
+38.4% / +21.7%, 64 B +2.4% / +3.4%. Flat MPMC keeps per-block header
generations because a packed array false-shares between consumer cores. See
`docs/validation/2026-11-07-ipc-performance/generation-array.md`.

Batch producers with a common payload length use
`Publisher.loanBatchSized(out, length)`, which writes the length into each
handle during allocation and avoids a per-loan `setLength` call (about 3-5% of
the producer instructions in the 64 B shape). Loans from `loanBatch`/
`loanBatchSized` can then go through `publishBatchTrusted`, which skips the
per-loan state/length validation on the flat, statistics-disabled fast path
(another 3.5-4.8% of instructions); the caller must not mutate or republish
those loans. The throughput mode uses one
producer and one consumer with a 1024-block ring
for payloads up to 64 KiB and 256 blocks above that (128 KiB to 512 MiB of
buffering). Buffer depth dominates the large-payload numbers: with 8 blocks
1 MiB throughput was ~15.7 M/s SPSC and ~9.6/8.1 M/s MPMC 2x2/4x4; 256 blocks
plus batch 32 raised those to ~63 and ~53/64 M/s (128 blocks is a lighter
option at 256 MiB: ~60 SPSC, ~50/37 MPMC; 64 blocks at 128 MiB is lower still).
For 64 B, 256 blocks gave ~72 M/s and 1024 blocks ~92 M/s; 2048 was flat.
Applications should size `block_count` and the batch to the desired in-flight
depth. Block-backed payloads use
`Publisher.loanBatch` + `Publisher.publishBatch`; inline payloads use
`publishSlice`. Volatile SPSC topics use the flat free-list allocator: a compact
`(generation, block_index)` array, producer pops and consumer pushes, and
publish does not write the block header. The consumer drains with
`Subscriber.takeBatch` and releases with `Received.releaseBatch`.

`Received.releaseBatch` releases flat-topic blocks and collects their packed
free-list entries in one pass, so the consumer does not build intermediate
block/handle arrays; batch release then pushes all entries with one free-list
CAS. Block batches also skip the slot timestamp when no QoS feature consumes
it. For multi-KiB blocks the consumer prefetches the block header four samples
ahead, because the block stride (block_size bytes) defeats the hardware
prefetcher; small blocks keep the original loop (prefetching them costs more
than it saves). `publishBatch` pushes loans through the block-only slot writer: it stores
the timestamp and handle only, and clears `kind`/`flags`/`length` when the topic
also supports inline samples so a reused slot is never misread. Block-only SPSC
topics (`inline_max_bytes == 0`, `keep_all`, overflow other than `drop_oldest`)
also use the cached-index ring, which skips the per-slot sequence word; see
`docs/validation/2026-11-07-ipc-performance/cached-ring.md`. When the QoS also
has no timestamp consumer, the ring packs two handles per 64-byte slot
(`compact_ring`) and halves the ring cache-line traffic; see
`docs/validation/2026-11-07-ipc-performance/compact-ring.md`. Inline throughput
uses `Publisher.publishSliceBatch` (up to 64 inline entries per ring update)
and a batched `takeBatch` that points each inline payload at its own
subscriber-owned entry; see
`docs/validation/2026-11-07-ipc-performance/inline-batch.md`. The benchmark
defaults to block-backed payloads (`--inline 0`); `--inline 32` exercises the
inline path, which reaches ~28 M/s for 1 B. Run-to-run variance is 5-20% on
idle P-cores and higher when the host is shared.

## Multi-producer / multi-consumer

```sh
./zig-out/bin/commz-ipc-bench --mpmc \
  --producers 4 --consumers 4 --payload 64 --iterations 1000000
```

| Producers | Consumers | Payload | messages/s (median) |
| --- | --- | --- | --- |
| 2 | 2 | 64 B | **68.6 M/s** |
| 4 | 4 | 64 B | **98.1 M/s** |
| 2 | 2 | 4 KiB | **72.3 M/s** |
| 4 | 4 | 4 KiB | **98.2 M/s** |
| 2 | 2 | 1 MiB | **60.0 M/s** |
| 4 | 4 | 1 MiB | **76.5 M/s** |

The MPMC path uses the Vyukov ring with reservation-based batch push/pop and a
16-byte `(seq, entry)` free ring: producers reserve with a head CAS, consumers
reserve with a tail CAS. `tryPopBatch` also reserves a range with one tail CAS
instead of one CAS per entry. Block-only batches take a direct path that
writes/reads only timestamp+handle+seq, skipping the intermediate 4 KiB
`Entry` array (13-15% fewer instructions for 2x2/4x4). The benchmark uses batch
128 for MPMC payloads up to 64 KiB (32 above) because the reservation CAS is
per batch: batch 32 -> 64 -> 128 moved 64 B 2x2/4x4 from ~61/78 to ~71/94 and
~75/90 M/s, and 4 KiB from ~60/76 to ~65/89 and ~73/91 M/s. Batched calls are
capped at 128 samples. The SPSC path uses packed 8-byte free entries.

Block-only MPMC rings without timestamps or header prefetch also use a fused
take: `takeMpmcBatch` reserves a run, copies each handle from its slot, releases
the slot, and builds the `Received` in one loop instead of filling intermediate
handle/timestamp arrays. Alternating A/B: 64 B 2x2/4x4 +5.2%/+4.9%, 1 MiB
+8.2%/+3.4%; the 4 KiB prefetch shapes stayed flat. See
`docs/validation/2026-11-07-ipc-performance/take-fusion.md`.

## Minimal RPC

```sh
./zig-out/bin/commz-ipc-bench --rpc --rpc-loan --payload 64 \
  --iterations 1000000 --warmup 10000
```

| Payload | before loan + view | after loan + view (median of 3) | copy one-way |
| --- | --- | --- | --- |
| 1 B | 428 ns | **182 ns** | **292 ns** |
| 64 B | 434 ns | **198 ns** | **301 ns** |
| 4 KiB | 445 ns | **200 ns** | **837 ns** |

Same-host iceoryx2 `benchmark-request-response` (2 M iterations, CPUs 4/6,
`ipc::Service`) measured ~349-393 ns one-way across its request/response
streams; commz's loan + zero-copy reply view is ~182-200 ns, roughly 2x lower.
Raw output: `docs/validation/2026-11-07-ipc-performance/raw-iceoryx2-rpc-2026-11-08.txt`.

The RPC benchmark creates request/reply topics with `block_count = 1` and
`spsc = true`, so they use the direct handoff. The server stages the reply and
releases the request block before publishing the reply; this removes a
request-block reuse race that the direct path would otherwise expose.

`--rpc-loan` uses `Client.loanRequest` so the request payload is written
directly in the shared-memory loan, and `receiveReplyView` so the reply is read
zero-copy. The 32-byte RPC header lives in the block header's metadata scratch
area, so the handoff line already carries it; the payload region is exactly the
application payload. `--rpc-copy` copies both. `--rpc-seq` serves the request
inline on the client thread, isolating the RPC machinery from the two
cross-core handoffs. Both client and server use a coarse-clock fast path for
deadlines more than 8 ms away and an exact clock read near the boundary, so the
common request does not pay for exact `clock_gettime` calls; timeouts of 16 ms
or less always use the exact clock. Request ids use a plain counter (the client
is single-threaded, like its SPSC publisher), avoiding an atomic RMW per call.

## CPU and waiting strategy

`takeSpinBlocking(timeout, spin_ns)` amortizes clock reads over 128 direct
probes or 64 other probes. The first clock tick establishes the timed interval;
the next checks its budget. Even zero timed spin therefore permits an initial
bounded window of up to 256/128 probes before `takeBlocking`, which sleeps on
the local eventfd or the shared futex.
A peer that replies inside the probe window never triggers a syscall or a long
spin.

The following older 64 B measurements precede recoverable direct ownership
and benchmark affinity/percentile corrections. Current controlled results
are recorded in `packages/ddsz/bench/RESULTS.md` (`--spins` sets `spin_ns`):

| spins | p50 round trip | one-way p50 |
| --- | --- | --- |
| 0 | 198 ns | 99 ns |
| 1 µs | 180 ns | 90 ns |
| 50 µs | 185 ns | 92 ns |
| 200 µs (default) | 194 ns | 97 ns |

The throughput benchmark pins one producer and one consumer and runs them flat
out, so each core is at 100% by design; that is the cost of maximum throughput,
not a side effect of low latency. At 94 M/s the per-message CPU cost is about
10-14 ns per side. For low-rate or power-sensitive workloads, set `spin_ns` to
0-1 µs (or call `takeBlocking` directly): idle consumers sleep in the kernel
and wakeup latency becomes microseconds (eventfd/futex plus scheduling).
Publishers only signal when `waiters` is non-zero, so an idle topic costs no
syscalls on the publish path.

## Environment tuning

For more stable absolute numbers:

```sh
# performance governor (requires root)
echo performance | sudo tee /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor

# pin the benchmark and avoid migration
taskset -c 2,4 ./zig-out/bin/commz-ipc-bench --payload 64

# optional: real-time priority (requires CAP_SYS_NICE)
chrt -f 80 ./zig-out/bin/commz-ipc-bench --payload 64
```

Also consider disabling deep C-states and isolating CPUs for the most stable
p99/p999 results. `--cpu-base` can move the pair away from busy cores.

## Caveats

- The governor is `powersave`, so absolute numbers depend on the current
  frequency and on other processes sharing the host. Run both implementations
  back-to-back for a fair comparison.
- `p999` is dominated by scheduler interrupts and CPU frequency changes.
- Neither benchmark uses real-time scheduling; iceoryx2 requests priority 255
  but the host policy may not grant it.
- This is a single-producer/single-consumer, zero-copy microbenchmark. It does
  not cover multi-producer contention or large history depths. Do not
  generalize the result beyond this shape.

## macOS validation (2026-11-15)

Host: macOS 26.6.2 (aarch64), shared developer machine. The benchmark binary
was built by `zig build`; the CPU pinning message is printed but macOS does not
guarantee the requested affinity. Commands:

```sh
./zig-out/bin/commz-ipc-bench --payload 64 --iterations 1000000 --warmup 10000 --total-timing
./zig-out/bin/commz-ipc-bench --payload 4096 --iterations 200000 --warmup 5000 --total-timing
./zig-out/bin/commz-ipc-bench --payload 1048576 --iterations 20000 --warmup 1000 --total-timing
./zig-out/bin/commz-ipc-bench --throughput --payload 64 --iterations 2000000
./zig-out/bin/commz-ipc-bench --throughput --payload 4096 --iterations 1000000
./zig-out/bin/commz-ipc-bench --fanout 2 --payload 64 --iterations 200000 --warmup 10000 --spins 5000000
./zig-out/bin/commz-ipc-bench --fanout-throughput --fanout 2 --payload 64 --iterations 1000000
```

Observed (single run, indicative only):

| Shape | Result |
| --- | --- |
| Direct handoff, 64 B, `--total-timing` | 203 ns RTT, 101 ns one-way |
| Direct handoff, 4 KiB, `--total-timing` | 200 ns RTT, 100 ns one-way |
| Direct handoff, 1 MiB, `--total-timing` | 218 ns RTT, 109 ns one-way |
| Throughput, 64 B | 158.5 M msgs/s |
| Throughput, 4 KiB | 191.5 M msgs/s |
| Fan-out latency, 2 subscribers, 64 B | 569 ns publish-to-all RTT, 284 ns one-way |
| Fan-out delivered throughput, 2 subscribers, 64 B, batch 64 | 28.5 M msgs/s |
| MPMC throughput, 2 producers / 2 consumers, 64 B | 50.8 M msgs/s |
| MPMC throughput, 4 producers / 4 consumers, 64 B | 62.9 M msgs/s |

Per-iteration `p50`/`p99` are reported as 0 on macOS because the available clock
resolution is coarser than one round trip; use `--total-timing` averages for
latency and treat this table as a smoke-test baseline, not a cross-platform
claim. Re-run on the target host and governor before quoting numbers.

Same-host iceoryx2 `bca7c77` measured 291-501 ns one-way (median 320) for
same-process 64 B `local`, and 275-349 ns (median 297) across a real process
boundary; commz measured 101-106 ns and 122-161 ns respectively in the same
session. The iceoryx2 macOS benchmark needed its affinity/priority calls
removed because its own affinity path panics on 18-core macOS. See
`docs/validation/2026-11-15-macos-iceoryx2/README.md` for commands, raw samples
and caveats.

## UDS control-plane benchmark (2026-12-18)

`commz-uds-bench` measures the Unix-domain control plane and the discovery
broker. `zig build uds-bench-build` always builds ReleaseFast dependencies
(even without `-Doptimize=ReleaseFast`), so a plain `zig build uds-bench` is
not measuring a Debug package.

```sh
zig build uds-bench -- --iterations 30000 --warmup 1000
zig build uds-bench -- --mode pair-fd --iterations 30000 --warmup 1000
zig build uds-bench -- --mode broker-session-heartbeat --iterations 30000 --warmup 1000
```

Modes:

- `pair`: two-thread persistent `socketpair` ping-pong (one heartbeat record).
- `pair-fd`: the same exchange with one `SCM_RIGHTS` descriptor per direction.
- `connect`: one-shot `Server`/`connect` + request/reply + close per iteration.
- `broker-heartbeat` / `broker-lookup`: one-shot `BrokerClient` request
  through the poll-driven broker.
- `broker-session-heartbeat` / `broker-session-lookup`: the same requests over
  one persistent `BrokerSession`.

Host: aarch64 Linux, 14 logical CPUs (benchmark affinity CPUs 2/4), performance
governor, shared host with load average ~18 during the runs. Three runs per
configuration; the tables report the median of the three runs. Absolute
numbers are noisy on this host; compare shapes measured in the same session.

Baseline (commit `9fa1475`, before the UDS optimization) vs final:

| Mode | baseline p50 | final p50 | final avg | note |
| --- | ---: | ---: | ---: | --- |
| `pair` | 16.2 µs | 15.5 µs | 16.4 µs | one syscall send fast path |
| `pair-fd` | 18.1 µs | 18.4 µs | 18.9 µs | `SCM_RIGHTS` cost dominates |
| `connect` | 23.0 µs | 22.4 µs | 27.8 µs | roughly flat on this noisy host |
| `broker-heartbeat` (one-shot) | 24.0 µs | 26.4 µs | 32.6 µs | poll event loop tradeoff |
| `broker-lookup` (one-shot) | 24.8 µs | 27.6 µs | 32.9 µs | poll event loop tradeoff |
| `broker-session-heartbeat` | n/a | 15.4 µs | 17.6 µs | persistent session |
| `broker-session-lookup` | n/a | 17.0 µs | 18.4 µs | persistent session |

The event loop keeps a persistent connection open and handles concurrent
clients, which adds one `poll` + one nonblocking `recvmsg` to one-shot requests
(the old broker accepted one connection and served one blocking request). For
repeated operations, `BrokerSession` removes connect/accept/close from every
request: in the final runs it is ~40% lower p50 than the one-shot broker path
and ~34% lower than the baseline one-shot broker. The broker also batches list
replies and isolates slow partial-record clients, which the one-shot latency
table does not show.

Raw baseline/final runs and validation commands:
`docs/validation/2026-12-18-uds-control/README.md`.
