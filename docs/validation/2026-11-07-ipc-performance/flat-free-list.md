# Flat free-list allocator

Date: 2026-11-08. Host: Intel Core i9-13900K, 32 logical CPUs, `powersave`
governor. Zig 0.16.0, `ReleaseFast`. Raw output:
`raw-flat-free-list.txt`.

## Problem

`perf` on the 64 B throughput benchmark attributed ~42% of cycles to
`Publisher.loanBatch` (including the inlined `Arena.allocBatch`). The intrusive
free list stored `next_free` and the generation in each block header, so a
32-block batch walked 32 block headers and paid one consumer-to-producer cache
line transfer per block. Publish then wrote the block header again, and the
consumer's `validate` read it, adding another transfer per message.

## Design

Volatile SPSC topics now use a compact free-list array instead of the
intrusive list:

- A new segment region holds `(generation: u32 << 32) | block_index: u32`
  entries, `max(2, nextPowerOfTwo(block_count))` of them. Eight entries share a
  cache line.
- `free_head` is the producer pop position; `free_tail` is the consumer push
  position. The producer pops a batch with one tail load, reads the entries,
  and stores the head with a release store. The consumer pushes a batch with one
  head load (capacity check), writes the entries, and stores the tail.
- A small `free_lock` serializes pushes because the producer may also push on
  cancel or eviction. Pops never take the lock.
- Publish no longer writes the block header for these topics: the ring slot's
  release store is the publication signal. The block header stays owned by the
  consumer (release writes it, validate reads it from its own cache).
- `validate` skips the block-state check in this mode; the generation check
  remains. The direct single-block handoff and transient-local (refcount/latch)
  topics keep the old state machine.
- MPMC topics use the same region as a 16-byte `(seq, entry)` Vyukov free ring:
  producers reserve with a head CAS, consumers reserve with a tail CAS, and the
  per-slot sequence makes the ring safe for concurrent pushes/pops. The SPSC
  path packs 8-byte entries contiguously (eight per cache line); the MPMC path
  uses 16-byte slots (four per line).
- `segment_header_bytes` grew from 384 to 448 for `free_list_offset`,
  `free_tail`, and `free_lock`; the free-list region sits between the ring and
  the block array. `abi_version_minor` is 7.

Eligibility: `spsc`, not direct, volatile durability. `Topic.arena.flat` reports
it.

## Results

Throughput (3 M messages, idle P-cores 4/6; raw output in
`raw-flat-free-list-clean.txt`):

| Payload | before (median) | after (best / median of 5) |
| --- | --- | --- |
| 1 B (inline) | 21.5-24.5 M/s | 19.7 / 19.6 M/s |
| 64 B | 16.5-16.8 M/s | **49.0 / 46.6 M/s** |
| 4 KiB | 14.5 M/s | **42.1 / 41.7 M/s** |
| 1 MiB | 9.4-9.8 M/s | **15.9 / 15.7 M/s** |

Cross-process throughput (child producer, parent consumer):

| Payload | before (median) | after (best / median of 5) |
| --- | --- | --- |
| 1 B | 19.6-24.2 M/s | 23.4 / 19.7 M/s |
| 64 B | 22.0-22.6 M/s | **37.6 / 37.1 M/s** |
| 4 KiB | 23.6-24.4 M/s | **42.4 / 33.0 M/s** |

The 64 B numbers are still somewhat bimodal (37-49 M/s) depending on which side
is the limiter; the median is ~2.8x the previous throughput. 1 B is the inline
path and does not touch the free list; its absolute number moves with the host
load, so it is not an improvement claim.

MPMC throughput (3 M messages, CPUs 4/6; raw output in
`raw-mpmc-flat-free.txt`):

| Producers | Consumers | Payload | before | after (median of 3) |
| --- | --- | --- | --- | --- |
| 2 | 2 | 64 B | ~12.1 M/s | **51.7 M/s** |
| 4 | 4 | 64 B | ~8.0 M/s | **74.3 M/s** |
| 2 | 2 | 4 KiB | ~13.1 M/s | **53.6 M/s** |
| 4 | 4 | 4 KiB | ~8.3-9.6 M/s | **71.4 M/s** |
| 2 | 2 | 1 MiB | ~4.9 M/s | **10.3 M/s** |
| 4 | 4 | 1 MiB | - | **8.8 M/s** |

Two changes drove this: `Ring.tryPopBatch` now reserves a range with one tail
CAS instead of one CAS per entry, and the MPMC allocator uses the flat free
ring instead of walking 32 block headers per batch. The 4x4 cases scale with
the extra producers/consumers; the 1 MiB cases are bounded by the per-message
accounting rather than the payload.

Latency is unchanged because the direct single-block handoff bypasses the ring
and the allocator: 64 B ping-pong p50 stayed at ~90-115 ns one-way depending on
host load, and the RPC loan path at ~280-300 ns one-way.

## Tests

- New unit tests: flat free-list repeated batch reuse (20 k messages, single
  thread), flat free-list two-thread batch stress with partial publishes and
  cancels (200 k messages), and a flat segment attach round trip.
- Full `zig build test` and `zig build test -Doptimize=ReleaseFast` pass.
- The benchmark's 3 M-message runs exercise the same producer/consumer shape.

## Follow-up: block-only batch slots

Block-only batches now write/read the ring slots directly from
`abi.MessageHandle` arrays instead of building an intermediate `RingEntry`
array on both sides. `takeBatch` also records the block pointer in each
`Received`, so `releaseBatch` takes the batched free-list push (one lock and one
tail store per batch) instead of one push per sample. The throughput benchmark
is producer-limited, so an alternating A/B against the previous binary was
neutral (64 B ~48 M/s both sides), but the change removes consumer-side lock
traffic and stack copies for consumer-limited or large-batch workloads.
`publishBatch` also skips the per-loan block validation/state/bookkeeping pass
for flat topics with statistics disabled; the block header is not part of the
publication signal there. `loanBatch` now fuses the SPSC free-list pop with the
loan construction (`Arena.allocBatchLoans`), removing the intermediate
`Allocation` array and a second pass over the loans; an alternating A/B at
64 B was neutral-to-slightly-better and 4 KiB improved by ~9%.

## Remaining

The flat free-list removed the allocator hotspot. The next profile is spread
across `loanBatch` (~22%), `takeBatch` (~18%), `publishBatch` (~17%), the
consumer take path (~14%), and `releaseBatch` (~9%).

A 16-byte flat published ring (`generation, length, offset`, producer head /
consumer tail, no per-slot sequence word) was implemented and benchmarked. An
alternating A/B at 64 B measured ~36 M/s for both the flat published ring and
the 64-byte sequence ring, so the ring shape was not the limiter and the
experiment was reverted. The remaining cost is per-message work (batch
preparation, validation, free-list accounting) and host scheduling, not ring
cache-line traffic. Further gains would need a smaller RPC metadata footprint
or a different batch API, not another ring layout.
