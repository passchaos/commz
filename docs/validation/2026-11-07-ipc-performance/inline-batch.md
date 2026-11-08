# Batched inline publish and take

## Motivation

Inline samples (payloads within `inline_max_bytes`, capped at 32 B) avoid the
block arena, but both sides were per-message: `publishSlice` built and pushed
one ring entry per call, and `takeBatch` fell back to a `take()` loop that
stopped after one inline sample because all inline payloads shared the
subscriber's single scratch buffer. That capped 1 B throughput at ~19 M/s while
the block-backed 64 B path reached ~71 M/s.

## Design

- `Publisher.publishSliceBatch(payloads)` builds up to 64 inline entries and
  pushes them with one `Ring.tryPushBatch` (one head store, one slot sequence
  store per entry). It stops at the first payload larger than the inline limit
  so the caller can publish the remainder through `publishSlice`. Topics with
  eviction/drop policies or transient-local durability fall back to the
  per-sample path to keep their accounting exact.
- `Subscriber.takeBatch` now pops full entries for inline-capable topics and
  converts both inline and block samples in one pass. The popped entries are
  stored in the subscriber (`inline_entries`), and each inline `Received`
  payload points into a distinct entry, so no second copy is needed. A batch
  returns at most 64 samples, matching the buffer count.
- The contract for inline payload lifetime is unchanged in spirit: payloads
  returned by one `take`/`takeBatch` call stay valid until the next call on
  that subscriber.

## Results (2026-11-08, CPUs 4/6, load ~5)

A/B against the same tree without the batched paths (4 alternating runs,
1 B payload):

| Shape | before | after |
| --- | --- | --- |
| in-process throughput | 18.88-19.07 M/s | 28.08-28.36 M/s |
| cross-process throughput | 18.80-19.37 M/s | 28.98-29.40 M/s |

The 64 B / 4 KiB / 1 MiB block paths are unchanged (they do not use inline
storage). Raw output: `raw-inline-batch.txt`.

## Caveats

- The inline path is still per-batch capped at 64 samples and is slower than
  the block-backed batch path (64 B reaches ~71 M/s); use block-backed topics
  when maximum throughput matters.
- Inline payload pointers alias subscriber-owned storage; do not retain them
  across the next `take`/`takeBatch` call.
- The producer's batch entry array is 4 KiB on the stack (64 x 64 B entries);
  the subscriber's entry array is the same size.
