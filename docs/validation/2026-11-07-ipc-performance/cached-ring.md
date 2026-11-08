# Cached-index SPSC ring

## Motivation

The sequence-word ring writes `slot.seq` on push and again on pop. For SPSC
topics the producer is the only writer of `ring_head` and the consumer the only
writer of `ring_tail`, so the sequence words are redundant: an acquire load of
the producer's head already publishes the slot contents to the consumer, and a
release store of the consumer's tail already returns the slot to the producer.

The cached-index variant removes the per-slot sequence word from the hot path:
the producer caches the consumer tail and the consumer caches the producer
head. The cached values are refreshed only when the local window is exhausted,
so a stale cache can only make a side believe there is less space or fewer
samples than there really is.

## Design

- `abi.Flags.cached_ring = 1 << 8` marks the mode in the segment header.
- `Ring.writeEntryAt` / `Ring.readEntryAt` write and read a slot without
  touching `slot.seq`; `ring_head`/`ring_tail` stores are the publication and
  reclamation signals.
- `Publisher.tail_cache` and `Subscriber.head_cache` are process-local. Both
  carry the segment `generation`; `Segment.reclaim` bumps the generation and
  resets head/tail/slots, which invalidates the caches on the next use.
- The batch paths (`pushBlockBatchCached`, `popBlockBatchCached`) amortize the
  cache checks over up to 64 handles.
- Eligibility is `spsc` + `inline_max_bytes == 0` + `keep_all` + overflow other
  than `drop_oldest`; `SegmentHeader.isValid` rejects a segment that sets the
  flag without `spsc` or with inline capability, so a hostile or corrupt header
  cannot mix the protocols.

Inline-capable topics are excluded: the single-message inline path is dominated
by the payload copy, and the cached-index bookkeeping measured slower there.
Direct topics never touch the ring, so the flag has no effect on them.

## A/B methodology

The baseline binary was built from the same tree with `cached_ring = false`
(the rest of the fast allocator unchanged). Runs alternate the two binaries and
use medians because the host is shared. Raw output: `raw-cached-ring.txt`.

The benchmark topic now disables inline storage when the payload exceeds the
inline limit (`effective_inline = 0`), matching `runCase` and
`runMultiProcess`; this enables the block-only ring writer for 64 B and 4 KiB
throughput topics in both A/B binaries.

## Results (2026-11-08, CPUs 4/6, load ~3)

| Payload | seq ring median | cached ring median |
| --- | --- | --- |
| 1 B (inline, cached disabled) | 19.4 M/s | 19.5 M/s |
| 64 B | 73.6 M/s | 73.4 M/s |
| 4 KiB | 56.5 M/s | 59.5 M/s |
| 1 MiB | 15.75 M/s | 15.32 M/s |

Instruction counts for 64 B batch-32 (`perf stat`, P-core):

```text
seq    884,523,501 / 884,288,129 / 884,778,196 instructions (4 M messages)
cached 818,582,877 / 815,124,293 / 813,194,945 instructions
```

The cached path executes ~8% fewer instructions per message. Wall-clock results
are phase-sensitive: earlier runs on a quieter host showed the sequence ring
ahead at 64 B batch 32 by ~8%, while batch 64 reversed the ranking; 4 KiB
favors the cached ring across batch sizes and runs (+5-20%). The mode is kept
because it is instruction-leaner, clearly faster for larger block payloads, and
neutral within noise at 64 B.

## Caveats

- The host is shared with other builds; absolute numbers swing 10-40% and the
  batch-size phase relationship changes the winner at 64 B.
- `drop_oldest`/`keep_last` topics pop on the publisher side, which would race
  with the consumer's head cache; they stay on the sequence ring.
- Reclaiming a segment while endpoints still hold cached indices is safe only
  because the generation check refreshes both caches; do not remove it.
