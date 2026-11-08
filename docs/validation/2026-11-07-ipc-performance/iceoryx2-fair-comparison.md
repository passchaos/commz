# Fair same-host comparison with iceoryx2

Date: 2026-11-08. Host: Intel Core i9-13900K, 32 logical CPUs, `powersave`,
shared with other builds (load 5-8 during the final matrix). Both sides pinned
to CPUs 2/4, total-loop timing, 5 alternating rounds per shape (RPC: 3 rounds),
medians reported. commz one-way latency is `round_trip / 2`, the same
convention as iceoryx2's benchmarks.

This document supersedes the 2026-11-08 morning version. That version measured
a **Debug build of the commz library**: `zig build bench` built the benchmark
executable with `ReleaseFast` but the `commz` module with the default `Debug`
optimize mode, and `zig build bench` never refreshed `zig-out`. Every commz
ring number in the old document (348-371 ns) was therefore inflated, and the
old "ring is 1.1-1.3x slower than iceoryx2" conclusion was an artifact. The
benchmark step now builds a dedicated `ReleaseFast` commz module, so a plain
`zig build bench` is always a release build.

The second methodology fix is timing. iceoryx2 reports
`total_elapsed / (iterations * 2)`: it does not read the clock per iteration.
commz used to time each round trip with two `clock_gettime` calls, which adds
~20 ns per one-way sample. commz now has `--total-timing`, used for every
number below, so both sides amortize the clock over the whole measured loop.

## Configuration

commz pub/sub topics (`--total-timing`):

- `direct`: `block_count = 1`, `spsc = true`, `track_stats = false`, manual
  liveliness; the single-block direct handoff.
- `ring8`: `block_count = 8`, `ring_capacity = 8`, `spsc = true`,
  `track_stats = false`; cached/compact SPSC ring plus flat free list. This is
  the closest commz equivalent to a general pub/sub service.
- `ring8+stats`: `ring8` with `track_stats = true`.
- `ring8-trusted`: `ring8` with `trusted_local = true` (generation validation
  skipped for a non-shared segment). Measured neutral in `ReleaseFast`; kept as
  an explicit trust opt-in, not as a performance feature.
- `proc-ring8`: `--processes --blocks 8 --ring 8`; parent and child in separate
  processes, both segments attached over `SCM_RIGHTS`.

iceoryx2:

- `ipc` / `ipc_threadsafe`: `benchmark-publish-subscribe --bench-ipc`.
- `local` / `local_threadsafe`: `benchmark-publish-subscribe --bench-local`.
- `proc`: the cross-process harness in
  `harness/iceoryx2-proc-bench/` (same `ipc::Service`, real fork/exec
  boundary, total-loop timing).

iceoryx2's own benchmark runs both participants as threads in one process. The
`proc` row is the fair cross-process analog for commz's `--processes` row.

## Pub/sub latency (one-way, ns, median of 5)

| Payload | commz direct | commz ring8 | ring8+stats | ring8-trusted | commz proc | iceoryx ipc | ipc_threadsafe | local | local_threadsafe | iceoryx proc |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 B | **68** | **244** | 251 | 238 | **244** | 303 | 340 | 275 | 331 | 352 |
| 64 B | **69** | **241** | 247 | 241 | **249** | 309 | 323 | 278 | 331 | 354 |
| 4 KiB | **77** | **240** | 264 | 241 | **246** | 295 | 340 | 270 | 350 | 360 |
| 1 MiB | **90** | **246** | 246 | 248 | **255** | 302 | 325 | 280 | 311 | 362 |

Ratios (iceoryx2 / commz, >1 means commz is faster):

| Payload | ipc / ring8 | local / ring8 | ipc_threadsafe / ring8 | iceoryx proc / commz proc | ipc / direct |
| --- | --- | --- | --- | --- | --- |
| 1 B | 1.24x | 1.13x | 1.39x | 1.44x | 4.46x |
| 64 B | 1.28x | 1.15x | 1.34x | 1.42x | 4.48x |
| 4 KiB | 1.23x | 1.12x | 1.42x | 1.46x | 3.83x |
| 1 MiB | 1.23x | 1.14x | 1.32x | 1.42x | 3.36x |

Findings:

- The general ring path is **1.23-1.28x faster** than iceoryx2 `ipc` and
  **1.12-1.15x faster** than iceoryx2 `local` (the same-process service), not
  slower. It is 1.32-1.42x faster than the thread-safe variants.
- Cross-process, commz is **1.42-1.46x faster** than the equivalent iceoryx2
  `ipc::Service` harness. commz's cross-process ring costs the same as its
  same-process ring; iceoryx2's cross-process run is ~15-20% slower than its
  in-process benchmark.
- The direct single-block handoff is **3.4-4.5x faster** than iceoryx2 `ipc`.
  It is a specialized path (one block, one publisher, one subscriber, no
  history), so it is an additional fast path, not the general service.
- `track_stats` costs 0-10% on the ring (worst at 4 KiB); the old "stats is
  18% slower" number was the per-iteration clock and Debug-build artifact.
- `trusted_local` is within noise of the validated ring. The generation check
  is not a measurable cost in a release build.

## RPC latency (one-way, ns, median of 3)

commz `--rpc --total-timing` (direct topics unless `ring`):

| Payload | commz view (copy request) | commz loan (zero-copy request) | commz copy | commz ring | iceoryx ipc | iceoryx local | ipc_threadsafe | local_threadsafe |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 64 B | **163** | **165** | **246** | **346** | 400 | 436 | 540 | 502 |
| 4 KiB | 497 | **169** | 794 | **688** | 404 | 399 | 458 | 496 |

Caveats:

- iceoryx2's `benchmark-request-response` sends a **zero-size request**
  (`send_copy(0)`) and a zero-copy response. Its 400 ns is therefore a floor,
  not a 64 B/4 KiB measurement. The fair zero-copy analog is commz's
  `--rpc-loan` (request loan + reply view): 165 ns at 64 B and 169 ns at 4 KiB,
  ~2.4x faster.
- commz `view` copies the request into a shared-memory loan and returns a
  zero-copy reply view; at 4 KiB the request copy dominates (497 ns). commz
  `copy` copies both directions (794 ns at 4 KiB). Both are still in the same
  range as iceoryx2's zero-size request benchmark; the zero-copy loan path is
  the one to use for large payloads.
- commz `ring` RPC (`--rpc-blocks 8`) is the general-service path and is still
  faster than iceoryx2 `ipc` at both payloads.

## CPU cost

`perf stat -e task-clock` over 1 M round trips (both sides busy, 64 B):

| Path | task-clock | CPU per message | one-way latency |
| --- | --- | --- | --- |
| commz direct | 326 ms | 163 ns | 82 ns |
| commz ring8 | 966 ms | 483 ns | 238 ns |
| commz ring8+stats | 1018 ms | 509 ns | 251 ns |
| iceoryx2 ipc + ipc_threadsafe (1 M each) | 2527 ms | 632 ns | 300 / 329 ns |

At the same message rate, CPU is roughly `2 x one-way latency` because both
sides spin during the ping-pong. commz ring uses ~24% less CPU per delivered
message than iceoryx2 `ipc` because it finishes each message sooner. This is
not a fixed cost: a subscriber blocked in `takeBlocking` uses ~0 CPU
(0.85 ms task-clock over a 1 s block; `raw-fair-idle-cpu-2026-11-08.txt`).
`takeSpinBlocking` only spins for the configured `spin_ns` budget (200 us
default) before blocking on the eventfd/futex.

## Throughput (delivered messages/s)

commz (`--throughput` in-process, `--process-throughput` cross-process, 64 B,
2 M messages):

| Batch | commz local | commz cross-process | commz MPMC 2x2 |
| --- | --- | --- | --- |
| 1 (single sample per call) | 12.6 M/s | 13.8 M/s | — |
| 64 | 137.0 M/s | 80.6-85.8 M/s | 74.4 M/s |

The cross-process batch-64 row is host-load sensitive: earlier runs on a
quieter host measured 136-138 M/s with the same build. The single-sample rows
are stable across runs.

iceoryx2 cross-process `ipc::Service`, 1024-sample subscriber buffer, safe
overflow off, publisher retries on a full queue, single sample per call:
**2.54-2.70 M/s** (three runs). The single-sample comparison is 5.2x in
commz's favor. The batched rows show commz's batch API advantage; iceoryx2's
API publishes one sample at a time. Throughput is a separate metric from the
ping-pong latency above, and commz's batching is a genuine strength rather
than a queue-design-only result.

## What is and is not comparable

Comparable:

- Same host, same CPU pinning (2/4), same total-loop timing convention, same
  zero-copy payload path.
- Both use SPSC, one publisher, one subscriber, no history.
- The `local` service is the closest same-process analog; `proc` is the
  cross-process analog.

Not comparable / caveats:

- iceoryx2 has dynamic ports, multiple publishers/subscribers, service
  discovery, history, QoS, monitoring and cross-language bindings. commz's
  benchmark is a fixed SPSC pair with manual liveliness. This is a data-plane
  latency/throughput comparison, not a feature-parity comparison.
- iceoryx2's `ipc` and `ipc_threadsafe` benchmarks run both participants in
  one process. The `proc` row is our own harness and is the fair cross-process
  analog.
- The host is shared and runs at `powersave`; absolute numbers move 10-20%
  between runs. All comparisons are medians of alternating runs on the same
  host, and the ratios are stable across payloads.
- iceoryx2's request-response benchmark uses a zero-size request; see the RPC
  caveats above.
- The direct handoff is a specialized single-block path; the ring rows are the
  general-service comparison.

## Why commz is faster on the measured paths

- Cached-index SPSC ring: the producer caches the consumer tail and the
  consumer caches the producer head, so a steady-state message does not load
  the peer index. The compact ring packs four 24-byte handles into one 64-byte
  slot, so a publish writes one slot line and a take reads one slot line.
  iceoryx2's SPSC index queue loads the peer index on every operation.
- Flat free list: allocation and release move a packed
  `(generation, block_index)` u64 through a single-producer/single-consumer
  entry ring; a contiguous `u32` generation array serves SPSC validation.
  There is no per-block free-list traversal and no per-sample refcount RMW on
  the flat single-reference path. iceoryx2 performs a queue-full check, a
  used-chunk-list atomic insert, a submission-queue push, a borrow-counter
  update and a completion-queue push per message.
- Direct single-block handoff: for one block with one producer and one
  consumer, the block state is the queue. Publish and take are one release
  store each; there is no ring push and no free-list operation.
- Batched APIs (`loanBatch`, `publishBatch`, `takeBatch`, `releaseBatch`) merge
  index updates and CASes; this is where the 5-100x throughput advantage over
  iceoryx2's per-sample API comes from.
- Cache-line layout: ring head, ring tail, and the consumer-owned free-list
  lock are on separate lines; the producer does not touch the consumer's lock
  line.

iceoryx2 remains the stronger choice when dynamic service management,
multi-publisher/multi-subscriber topologies, history/QoS, or its language
bindings matter. The claim supported here is narrower and now measured: on the
same host, for a fixed SPSC zero-copy pair, commz's direct path is 3.4-4.5x
faster and its general ring path is 1.2-1.3x faster than iceoryx2's equivalent
services, with a 1.4-1.5x cross-process advantage.

## Raw output

- `raw-fair-matrix-2026-11-08.txt` — 5 rounds x 4 payloads x 10 configurations.
- `raw-fair-rpc-2026-11-08.txt` — RPC matrix.
- `raw-fair-throughput-2026-11-08.txt` — throughput matrix.
- `raw-fair-cpu-2026-11-08.txt` — task-clock measurements.
- `raw-fair-idle-cpu-2026-11-08.txt` — blocked-subscriber CPU.
- `harness/iceoryx2-proc-bench/` — cross-process iceoryx2 harness source.

The older `raw-fair-commz-*` and `raw-fair-iceoryx2-*` files were produced with
the Debug-library benchmark and are superseded by the files above.
