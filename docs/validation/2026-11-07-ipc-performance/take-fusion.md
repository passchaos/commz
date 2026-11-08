# Fused compact take path

Date: 2026-11-08. Host: Intel Core i9-13900K, 32 logical CPUs, `powersave`,
shared with other builds (load ~10-12).

## Problem

`perf annotate` on the 64 B throughput shape (batch 64) attributed ~35% of
`Subscriber.takeBatch` cycles to two stores in the four-times-unrolled handle
copy:

```
19.83%  mov %rdi,0x10(%r13)   ; handle.length -> intermediate handles[i]
15.29%  mov %rdi,0x40(%r13)   ; next handle field
```

The generic block-only path popped the ring into a stack array of
`MessageHandle` (24 B per sample) plus a `timestamp` array, then converted that
array into `Received` (80 B per sample) in a second pass. The compact ring
already guarantees block-only samples with no timestamp consumer, so the
intermediate arrays were pure overhead: a 24 B store and a 24 B load per
message.

## Change

`Subscriber.takeBatch` now dispatches compact rings that do not use the
multi-KiB header prefetch path to `takeCompactBatch`, which:

- loads each `MessageHandle` straight from the compact ring slot,
- validates it and builds the `Received` in the same iteration,
- advances `ring_tail` once after the batch, preserving the pop-before-publish
  safety of the generic path,
- consumes the whole popped range on a validation error, matching the existing
  pop-then-convert behavior.

The 4-64 KiB prefetch path keeps the intermediate handle array because it needs
the handles to prefetch block headers ahead of the conversion loop.

## Results

Alternating A/B, three runs each, medians (`--throughput` /
`--process-throughput`, default batch 64/32):

| Shape | before | after | change |
| --- | --- | --- | --- |
| in-process 1 B | 139.2 M/s | 155.9 M/s | +12.0% |
| in-process 64 B | 138.5 M/s | 151.9 M/s | +9.6% |
| in-process 4 KiB | 84.2 M/s | 84.4 M/s | +0.2% (control) |
| in-process 1 MiB | 81.4 M/s | 90.2 M/s | +10.7% |
| cross-process 1 B | 141.2 M/s | 155.7 M/s | +10.3% |
| cross-process 64 B | 140.6 M/s | 154.7 M/s | +10.0% |
| cross-process 4 KiB | 85.4 M/s | 85.0 M/s | -0.5% (control) |
| cross-process 1 MiB | 84.1 M/s | 87.0 M/s | +3.4% |

The 4 KiB shape is the control: it uses `prefetch_block_headers`, so its code
path is unchanged and it stayed flat. Median instruction counts for the 64 B
in-process shape dropped from ~1.17 G to ~0.82 G for 20 M messages (-30%);
host-load spin retries make the 4 KiB instruction counts too noisy to compare.

Ping-pong and RPC use the direct single-block handoff, not the compact ring;
they were unchanged within noise (64 B ping-pong p50 180 ns, RPC loan p50
293-330 ns in the same session).

## MPMC extension

The same fusion applies to MPMC block-only rings without timestamps or header
prefetch. `takeMpmcBatch` reserves a run with one tail CAS, copies each handle
out of its slot, releases the slot for reuse, and builds the `Received` in the
same loop; the generic path filled intermediate handle and timestamp arrays.
Alternating A/B medians (three runs):

| Shape | before | after | change |
| --- | --- | --- | --- |
| MPMC 2x2 64 B | 76.8 M/s | 80.7 M/s | +5.2% |
| MPMC 2x2 4 KiB | 73.6 M/s | 73.2 M/s | -0.6% (control) |
| MPMC 2x2 1 MiB | 55.2 M/s | 59.7 M/s | +8.2% |
| MPMC 4x4 64 B | 94.4 M/s | 99.1 M/s | +4.9% |
| MPMC 4x4 4 KiB | 94.4 M/s | 95.9 M/s | +1.5% (control) |
| MPMC 4x4 1 MiB | 72.6 M/s | 75.0 M/s | +3.4% |

The 4 KiB MPMC shape uses `prefetch_block_headers` and is the control; it
stayed flat. The MPMC stress test (`block_size = 128`, four producers and four
consumers, per-message sequence validation) exercises the fused path and
passes in Debug and ReleaseFast.

## Raw output

- `raw-take-fusion-ab-2026-11-08.txt`: alternating before/after runs.
- `raw-mpmc-fusion-ab-2026-11-08.txt`: MPMC 2x2/4x4 before/after runs.
- `raw-final-2026-11-08-fused.txt`: full matrix with the fused path.
