# Contiguous flat generation array

Date: 2026-11-08. Host: Intel Core i9-13900K, 32 logical CPUs, `powersave`,
shared with other builds (load 8-20 during the runs; A/B runs alternate).

## Problem

`perf annotate` on the 4 KiB SPSC throughput shape attributed **73.5%** of
`Received.releaseBatch` cycles to the instruction after the block-generation
load:

```
73.50%  inc %rcx        ; block.generation.load(.monotonic) + 1
```

The generation lives in the 64-byte block header, and block headers are one
block stride apart. For 4 KiB payloads the stride is 8 KiB, so a 64-sample
batch touches 512 KiB of headers; the lines validated during `take` are often
evicted before `release`, turning each release into a cache miss. Validation
(`take`) reads the same field, and `validate` also touches the header for
non-flat topics.

## Design

- `Layout.compute` reserves a contiguous `u32` generation array after the data
  region. The data offset is unchanged, so block addresses and cache mappings
  do not move. ABI minor moved to 10 and `SegmentHeader.generation_offset`
  records the array offset.
- Flat **SPSC** topics read and bump generations in the array:
  `Arena.validate` compares `generations[index]` with the handle,
  `releaseFlatBlockEntry` / `releaseBlock` / `releaseBlocks` bump the array and
  never touch the block header. The free-list entry already carries the
  generation, so allocation is unchanged.
- Flat **MPMC** topics keep per-block header generations. A packed array
  false-shares between consumer cores (measured 15-27% regression for 4x4), so
  the array is only used when there is a single consumer.
- `prefetch_block_headers` is disabled for flat SPSC topics: validation no
  longer reads headers, so the prefetch path was pure overhead. Flat SPSC 4-64
  KiB topics now use the fused `takeCompactBatch` path.
- `Segment.initialize`/`reclaim` fill the array; `isValid` checks that it lies
  after the blocks and inside `total_size`.

## Results

Alternating A/B medians of three, default batch sizes
(`raw-generation-array-ab-2026-11-08.txt`):

| Shape | before | after | change |
| --- | --- | --- | --- |
| in-process 64 B | 154.2 M/s | 157.9 M/s | +2.4% |
| in-process 4 KiB | 82.0 M/s | 155.5 M/s | **+89.5%** |
| in-process 1 MiB | 85.7 M/s | 118.6 M/s | **+38.4%** |
| cross-process 64 B | 156.1 M/s | 161.4 M/s | +3.4% |
| cross-process 4 KiB | 83.4 M/s | 154.8 M/s | **+85.6%** |
| cross-process 1 MiB | 86.5 M/s | 105.2 M/s | **+21.7%** |

Quiet-run 1 B A/B: 153.2 -> 158.1 M/s (+3.2%). The 4 KiB and 1 MiB gains
disappear if the generation array is used for MPMC: 4x4 64 B/4 KiB/1 MiB moved
-2.5%/-0.6%/-2.8% with the SPSC-only design, within host noise but consistently
slightly negative.

MPMC medians in the same A/B (SPSC-only array): 2x2 64 B/4 KiB/1 MiB 68.6 /
72.3 / 60.0 M/s, 4x4 98.1 / 98.2 / 76.5 M/s.

The full matrix run in the same session was hit by a host load spike
(1 B/64 B dropped to ~96 M/s), so the A/B table above is the authoritative
measurement.

## Rejected follow-ups (2026-11-08)

- **MPMC-only padded array.** A second 64-byte-stride array was reserved for
  large blocks and used only by flat MPMC, keeping the packed 4-byte array for
  SPSC. It still did not pay: 2x2 4 KiB -3%, 4x4 4 KiB +2.9%, 1 MiB neutral to
  -2%, and 64 B regressed slightly from code layout. Reverted; the padded array
  cannot match the packed array's line count, and the existing take-time header
  prefetch already hides most header misses.
- **Release generation from the handle.** Using `handle.generation + 1` instead
  of loading the array entry was neutral (64 B -0.3%, 1 MiB +0.9%, 4 KiB noisy)
  and weakened the double-release guard, so the authoritative array load was
  restored.
- **Release-time header prefetch.** Prefetching MPMC block headers four samples
  ahead in `Received.releaseBatch` was neutral (2x2 -2%, 4x4 +0.3%) and was
  reverted byte-for-byte.

The packed 4-byte SPSC array plus per-block header generations for MPMC remains
the final layout.

## Rejected micro-experiments (later 2026-11-08)

These were measured after the generation array and reverted when they did not
clear host noise:

- **RPC dispatch single scan.** Resolving the handler entry once instead of
  scanning the descriptor and then the entries was p50-neutral (135 -> 133-136
  ns, `--rpc-seq`) with one method; the second scan is negligible.
- **64-byte `Received`.** Removing `block`/`flags`/`kind` (deriving the block
  from the handle and inline from `offset == 0`) made the struct one cache line
  but added `blockAtOffset` math to release; 64 B was neutral, 4 KiB/1 MiB were
  noisy or worse. Reverted from a saved tree.
- **Cold branch hints.** `@branchHint(.cold)` on validation failures looked
  +7% in one 64 B run but repeated A/B was neutral; reverted byte-for-byte.
- **Allocator batch cap 128.** `allocBatch`/`allocBatchLoans` capped at 64, so
  the MPMC benchmark's batch 128 used two free-list CAS reservations. Raising
  the cap to 128 was mixed (2x2 1 MiB +2%, 2x2 4 KiB -2.7%, 4x4 4 KiB +4.6%,
  64 B slightly worse) and reverted.

After these, incremental changes are below the host's run-to-run noise
(load 7-20). Further gains need a structural change such as MPMC free-list
sharding or per-producer caches, which trade block lifetime/stat accounting for
lower CAS contention.

## Raw output

- `raw-generation-array-ab-2026-11-08.txt`: alternating before/after runs for
  SPSC and MPMC.
- `raw-padded-generation-rejected-2026-11-08.txt`: padded-array SPSC/MPMC
  rejection runs.
