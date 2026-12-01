# Several writers into one reader

The starting checkpoint is 2d98700. Every earlier throughput measurement used a
single writer. Real systems usually have several, and the receive path kept a
one-entry cache for "the remote writer of the current burst"
(`cached_endpoint`). When writers interleave, that entry misses on every DATA
submessage and each sample costs a hash lookup.

## Harness

The protocol adapters gained three benchmark-only variables so N processes can
feed one reader without weakening the gates:

- `DDSZ_BENCH_SEQ_BASE` offsets each writer's sequence numbers, so writers
  occupy disjoint ranges of the reader's total stream.
- `DDSZ_BENCH_TOTAL` is the combined sample count used by the end marker.
- `DDSZ_BENCH_MULTI_WRITERS` tells the reader that timestamps differ between
  writers and that elapsed time should be measured from the first received
  sample rather than from a writer-supplied timestamp.
- `DDSZ_BENCH_START_NS` is a system-wide monotonic instant every writer waits
  for before its first write, so a fan-in measurement covers real overlap.

Uniqueness, per-sequence completeness, duplicate and payload checks are
unchanged; only the single-writer timestamp assumption is relaxed.

An early attempt to run this comparison was invalid: leftover processes from
previous experiments drove the load average to about 2000 and produced
meaningless numbers (262 ms for 2000 samples, 868 "lost" reliable samples).
Those processes were cleaned up and every number below was taken at a load
average below 15.

## Change

`Participant.endpoint_cache` is now a direct-mapped array of eight
`*EndpointRecord` slots indexed by a hash of the writer GUID. Endpoint map
mutations (insert or remove) clear the whole array, which is the same condition
under which the old single entry was invalidated, so cached pointers can never
dangle across a rehash.

endpoint-cache-ab.json alternates the single-entry and eight-entry builds over
three rounds per writer count, 2000 reliable batched samples at 256 bytes, all
delivered without loss:

| Writers | Single entry, median | Eight entries, median |
| --- | --- | --- |
| 1 | 0.94 ms | 0.79 ms |
| 2 | 1.33 ms | 0.59 ms |
| 4 | 5.01 ms | 3.06 ms |

The gain is largest at two writers (2.3x) where the interleaving is heaviest
relative to the sample count. Individual runs vary; the retained range
includes a 4.35 ms eight-entry observation at two writers.

A single four-writer cross-engine run on the same idle host measured ddsz
3.06 ms against FastDDS 7.13 ms and CycloneDDS 11.92 ms. Those three numbers
are one run each and include writer startup skew, so they are indicative only.

## Cache width and a start barrier

Two earlier attempts to compare eight and sixteen slots disagreed, because the
writers started several milliseconds apart and each run measured a different
overlap window. The adapters therefore gained `DDSZ_BENCH_START_NS`: every
writer spins on the system-wide monotonic clock until the same instant before
its first write, so the reader observes genuine concurrency.

endpoint-cache-barrier.json alternates eight and sixteen slots over four
rounds per writer count with that barrier, 4000 reliable batched samples and no
loss anywhere:

| Writers | Eight slots, median | Sixteen slots, median |
| --- | --- | --- |
| 1 | 1.98 ms | 2.33 ms |
| 2 | 6.66 ms | 2.60 ms |
| 4 | 9.16 ms | 3.74 ms |
| 8 | 8.00 ms | 7.15 ms |

Sixteen slots is 2.4-2.6x faster at two and four writers, marginally better at
eight, and a wash at one where no collisions can occur. The sixteen-slot cache
is what ships; thirty-two slots showed no further consistent gain and its
measurements are not retained separately.

The earlier single-entry versus eight-slot table above was taken before the
barrier existed. It still holds directionally, and the barrier data confirms
that wider caching is what removes the interleaving penalty.

## Cross-engine fan-in

multiwriter_cross_probe.py runs the same barrier for all three engines, two
rounds per writer count, 4000 reliable batched samples at 256 bytes. Every
attempt delivers all samples with no loss:

| Writers | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| 2 | 2.63 ms | 21.44 ms | 9.97 ms |
| 4 | 3.48 ms | 21.31 ms | 8.72 ms |

ddsz is 3.8-8.2x faster with two writers and 2.5-6.1x with four. FastDDS stays
near 21 ms regardless of writer count, which is consistent with the matching
and receive costs already measured in the single-writer comparisons rather than
with fan-in specifically.

## Verification

`zig build test-all -j1` passes 506 unit tests (one skipped) and 213
integration tests. The standard two-process comparison still passes with
unchanged latency and throughput: reliable ping p50 8.2–8.3 us, best-effort
ping 7.7–8.0 us, best-effort batch-32 delivery 5.8–6.0 ms with no loss, and
reliable batch-32 13.0–13.8 ms (endpoint-cache-compare.json).

Reproduce:

    zig build test-all -j1 --summary all
    python3 -B bench/protocol/evidence/endpoint_cache_ab.py
