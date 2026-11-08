# Compact cached SPSC ring

## Motivation

The cached-index SPSC ring removes per-slot sequence words, but each 64-byte
slot still carries only one 24-byte handle. The producer and consumer exchange
one cache line per message. For block-only topics whose QoS never consumes the
per-sample timestamp, the kind/flags/timestamp/length words are dead weight:
the handle already carries the block offset and length, kind is always `data`
and flags are always zero.

## Design

- `abi.Flags.compact_ring = 1 << 9` marks the mode in the segment header. It
  requires `cached_ring`, `spsc`, `inline_max_bytes == 0` and no
  timestamp-consuming QoS (`lifespan`, `deadline` or an automatic liveliness
  lease); `SegmentHeader.isValid` rejects other combinations.
- The 64-byte slot is reinterpreted as two 24-byte handles (offsets 0 and 24,
  16 bytes unused). The ring head/tail positions count handles, so the logical
  capacity is twice the physical slot count; `Ring.logicalCapacity` is used by
  the cached push/pop free-space checks.
- `Ring.writeEntryAt`/`readEntryAt` write/read a single handle in compact mode
  and synthesize `kind = data`, `flags = 0`, `timestamp = 0` on read.
- `pushBlockBatchCached`/`popBlockBatchCached` write/read handles directly and
  skip the timestamp store/load.
- `Topic.attach` rejects a timestamp-consuming QoS on a compact segment, so an
  attacher cannot silently drop deadlines. `Segment.reclaim` keeps the flag and
  the existing slot reset (zeroed slots) clears both handle halves.
- The physical segment layout is unchanged; only the interpretation of the
  slot and the logical head/tail capacity differ. `abi_version_minor` moved to
  8 so older builds reject compact segments instead of misreading them.

## Results (2026-11-08, CPUs 0/2, host shared)

Alternating A/B against the same tree without the compact mode:

| Shape | before | after |
| --- | --- | --- |
| SPSC 64 B | 86-91 M/s | **105-108 M/s** |
| SPSC 1 B (block-backed) | ~104 M/s (pre-compact 94) | **104-107 M/s** |
| SPSC 1 MiB | 57-62 M/s | **68-72 M/s** |
| cross-process 64 B | 71-91 M/s | **83-119 M/s** |
| cross-process 1 MiB | 57-66 M/s | **74-75 M/s** |
| SPSC 4 KiB | ~72 M/s | ~72 M/s (neutral) |

The 4 KiB shape is limited by block-header traffic (already prefetched), so
halving the ring lines does not move it. Raw output: `raw-compact-ring.txt`.
Later, flat SPSC generations moved to a contiguous array
(`generation-array.md`), so flat SPSC 4 KiB no longer reads block headers at
all and uses the fused compact take path instead of header prefetching.

## Caveats

- Only block-only cached SPSC topics qualify; inline topics, MPMC topics and
  topics with deadline/lifespan/lease keep the normal 64-byte slots.
- The logical ring capacity doubles, but `block_count` still bounds in-flight
  samples; the extra logical space is never used beyond the block count.
- `Ring.len()` reports handle counts for compact topics; it is only used by
  `keep_last`, which is not eligible for the cached ring.

## Update 2026-11-08: four-entry variant rejected

A follow-up packed four 16-byte entries `(offset u64, generation u32, length
u32)` per 64-byte slot, quadrupling logical capacity and halving ring
cache-line traffic again. It was measured against the two-handle build with the
same batch defaults (alternating runs, shared host):

| Shape | two-handle | four-entry | instruction change |
| --- | --- | --- | --- |
| in-process 64 B | 136.3 M/s median | 142.2 M/s median | -8.0% |
| in-process 4 KiB | 84.7 M/s median | 84.2 M/s median | +1.6% |
| cross-process 64 B | 139.8 M/s median | 136.5 M/s median | n/a |
| cross-process 4 KiB | 87.1 M/s median | 85.8 M/s median | n/a |
| cross-process 1 MiB | 78.9 M/s median | 79.9 M/s median | n/a |

The in-process 64 B instruction count dropped, but the quiet-run wall clock was
flat and cross-process 64 B/4 KiB moved slightly backwards. The result says the
slot payload lines are not the limiting transfer: the producer/consumer index
lines and the allocator dominate, so a fourth packing did not pay for the ABI
change and extra handle reconstruction. The experiment was reverted; the
two-handle layout and `abi_version_minor = 9` remain.

## Fused take path (2026-11-08)

The generic block-only take popped handles into a stack array and then
converted that array into `Received`; `perf annotate` showed ~35% of
`takeBatch` cycles in that intermediate copy. Compact rings are block-only and
never carry timestamps, so `takeBatch` now dispatches them (when the multi-KiB
prefetch path is off) to `takeCompactBatch`, which reads each handle from the
slot and builds the `Received` in one loop. Alternating A/B medians: 1 B
+12.0%, 64 B +9.6%, 1 MiB +10.7% in-process and +10.3% / +10.0% / +3.4%
cross-process; the 4 KiB prefetch shape is unchanged. Details:
`take-fusion.md`.

