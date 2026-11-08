# Direct single-block handoff

Date: 2026-11-08. Host: Intel Core i9-13900K, 32 logical CPUs, `powersave`
governor, ~3.6 GHz. Zig 0.16.0, `ReleaseFast`. Raw output:
`raw-direct-handoff.txt`.

## Design

Block-backed low-latency topics used to move every sample through two shared
structures:

1. the block header (state, generation, payload length), and
2. a 64-byte ring slot (sequence word + handle).

For a topic with one block and one producer/consumer, the ring is redundant: at
most one sample can be in flight, so the block state is the queue. The direct
handoff path removes the ring from the hot path:

- `Topic.create` marks a topic `direct` when it is `spsc`, `block_count == 1`,
  `keep_all`, `block` overflow, volatile durability and no lifespan.
- `Publisher.loan` uses `Arena.allocDirect`, which does not claim the block in
  shared memory. The block stays `free` until publish, so the consumer cannot
  observe a partially written sample.
- `Publisher.publish` stores the payload length and then the `published` state
  with a release store. That store is the handoff signal.
- `Subscriber.take` loads the state with an acquire load, stores `taken`, and
  reads the payload length and generation from the same header cache line.
- `Received.release` bumps the generation and stores `free`; the producer's next
  `allocDirect` observes it.

A ping-pong hop therefore transfers one cache line instead of two. Inline
storage is ignored on direct topics because the block handoff is cheaper than
the ring inline path (`publishSlice` uses the block path).

`BlockState.taken` was added so a second `take` cannot return the same sample
while it is still held by the subscriber. `abi_version_minor` is 6.

## Results

### Ping-pong (2 threads, CPUs 2/4)

Best-of-three one-way p50 per payload (the host was shared; see caveats):

| Payload | before direct | after direct | improvement |
| --- | --- | --- | --- |
| 1 B | 136-140 ns (inline) | 90 ns | ~1.5x |
| 64 B | 241 ns | 89 ns | ~2.7x |
| 4 KiB | 240 ns | 88 ns | ~2.7x |
| 1 MiB | 236 ns | 85 ns | ~2.8x |

Median-of-three values under the same shared host were 96 / 122 / 122 / 95 ns;
the spread is host contention, not a code path change.

### Cross-process ping-pong (fork + `SCM_RIGHTS`)

| Payload | before | after (best / median of 3) |
| --- | --- | --- |
| 1 B | 228 ns | 88 / 119 ns |
| 64 B | 225 ns | 99 / 122 ns |
| 4 KiB | 214 ns | 96 / 123 ns |
| 1 MiB | 201 ns | 97 / 98 ns |

### Minimal RPC (`--rpc --rpc-loan`, CPUs 2/4)

The RPC topics are created with `block_count = 1`, `spsc = true`, so they also
use the direct handoff. The server stages the reply and releases the request
block before publishing it, which removes a request-block reuse race that the
direct path exposed.

| Payload | before (one-way) | after direct handoff | after RPC metadata move |
| --- | --- | --- | --- |
| 1 B | 428 ns | 302 ns | **196 ns** |
| 64 B | 434 ns | 296 ns | **200 ns** |
| 4 KiB | 445 ns | 265 ns | **196 ns** |

The last column comes from moving the 32-byte RPC header into the block
header's metadata scratch area; see `rpc-metadata.md`. `--rpc-copy` (both
request and reply copied) improved less because the copies dominate: ~233 ns
one-way for 64 B and ~829 ns for 4 KiB.

### Throughput (1 producer, 1 consumer, 256 blocks)

| Payload | messages/s (median of 3) |
| --- | --- |
| 1 B (inline) | 21.5-24.5 M/s |
| 64 B | 16.5-16.8 M/s |
| 4 KiB | 14.5 M/s |
| 1 MiB | 9.4-9.8 M/s |

The throughput producer now uses `loanBatch`/`publishBatch` for every
block-backed payload (not only <=256 B). For 1 MiB this moved the handoff from
~7.5 M/s to ~9.5 M/s; the consumer already drained with `takeBatch`. Inline
payloads still use `publishSlice`.

### Cross-process throughput

| Payload | messages/s (median of 3) |
| --- | --- |
| 1 B | 19.6-24.2 M/s |
| 64 B | 22.0-22.6 M/s |
| 4 KiB | 23.6-24.4 M/s |

### MPMC

| Producers | Consumers | Payload | messages/s (median) |
| --- | --- | --- | --- |
| 2 | 2 | 64 B | 12.1 M/s |
| 2 | 2 | 4 KiB | 13.1 M/s |
| 2 | 2 | 1 MiB | 4.9 M/s |
| 4 | 4 | 64 B | 8.0 M/s |
| 4 | 4 | 4 KiB | 8.3-9.6 M/s |

### iceoryx2 reference (same host, CPUs 2/4)

```text
iceoryx2::service::ipc::Service            ::: Latency: 321 ns, 300 ns, 294 ns
iceoryx2::service::ipc_threadsafe::Service ::: Latency: 346 ns, 324 ns, 323 ns
```

commz 64 B direct handoff measured 137 / 92 / 135 ns one-way in the same
window (best 92 ns). The comparison is same-host and back-to-back, but the host
was shared with other builds.

## Throughput follow-up

The `allocBatch` bottleneck described in the first version of this file was
addressed by the flat free-list allocator. See `flat-free-list.md`: volatile
SPSC topics now pop/push `(generation, block_index)` entries from a compact
array, publish no longer writes the block header, and 64 B throughput reached
49.3 M/s best (31.5 M/s median on the shared host) versus 16.5 M/s before.
The direct handoff and the flat free list are independent: direct topics bypass
the ring, flat topics use the ring but skip the block-header handoff.

## Caveats

- The host was running other workloads during the run (`load average` ~7-11);
  absolute numbers move 20-40% between runs. Best-of-three is the most useful
  latency figure; medians include scheduler contention.
- `p999` is dominated by scheduler interrupts.
- This is a single-producer/single-consumer microbenchmark; MPMC and throughput
  numbers are reported separately and have larger variance.
- The `--rpc-seq` benchmark mode measures the RPC machinery without cross-core
  handoff (160 ns per call for 64 B); the threaded number includes two
  cross-core handoffs.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig build -Doptimize=ReleaseFast
./zig-out/bin/commz-ipc-bench --payload 64 --iterations 2000000
./zig-out/bin/commz-ipc-bench --processes --payload 64 --iterations 500000 --warmup 1000
./zig-out/bin/commz-ipc-bench --throughput --payload 64 --iterations 2000000
./zig-out/bin/commz-ipc-bench --process-throughput --payload 64 --iterations 2000000
./zig-out/bin/commz-ipc-bench --mpmc --producers 2 --consumers 2 --payload 64 --iterations 1000000
./zig-out/bin/commz-ipc-bench --rpc --rpc-loan --payload 64 --iterations 1000000
./zig-out/bin/commz-ipc-bench --rpc --rpc-seq --payload 64 --iterations 1000000
```
