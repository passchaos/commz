# Free-list lock placement and batch default

Date: 2026-11-08. Host: Intel Core i9-13900K, 32 logical CPUs, `powersave`,
shared with other builds (load 10-12). Absolute numbers move 10-30% with host
load; the A/B runs below alternate the two binaries and compare medians.

## Problem

`perf annotate` on the 64 B throughput shape (batch 32, pre-change binary)
showed `pushFreeEntries` at 14.5% of core cycles, split between two stalls:

- 61.6% on the `lock cmpxchg` result of `free_lock`, because `free_lock` and
  `free_tail` shared one cache line. The producer loads `free_tail` every
  allocation batch, so the consumer had to pull the line back before every
  release batch.
- 21.8% on the `free_head` load used for the free-list occupancy guard. That
  line is producer-owned and was written by the preceding allocation batch.

`loanBatchSized` also showed 13.4% on the `free_tail` load and 28.5% on the
dependent subtract; that transfer is the producer learning how many blocks the
consumer returned, so it is inherent to the queue and is amortized by batching.

## Changes

1. `free_lock` moved from the `free_tail` line (offset 400) to the
   consumer-owned ring-tail line (offset 328). The consumer writes
   `ring_tail` on every take batch and the producer reads it only when its
   cached ring tail says the ring is full, so the lock CAS is normally a local
   L1 hit.
2. The consumer push no longer loads `free_head` or performs the occupancy
   guard. The producer validates the free-list occupancy when it pops
   (`tail - head > capacity`) and drops the oldest entries instead of reading
   overwritten slots. The guard is now on the side that already reads both
   indices.
3. ABI minor bumped to 9 for the header field move.

## Batch default

The per-batch cost is dominated by the cross-core index transfers above, so the
benchmark's throughput default moved from 32 to 64 for payloads up to 64 KiB
(the 256-block 1 MiB ring keeps 32). Sweep (20 M messages, 64 B unless noted,
three runs each):

| Shape | batch 32 | batch 64 | batch 128 |
| --- | --- | --- | --- |
| in-process 1 B | 107-114 | 131-136 | 129-132 |
| in-process 64 B | 117-119 | 137-143 | 136-143 |
| in-process 4 KiB | 74-78 | 78-80 | 78 |
| in-process 1 MiB | 74-78 | 69-75 | 71-73 |
| process 64 B | 115-121 | 126-136 | 139-142 |
| process 4 KiB | 78-80 | 81 | 82-84 |
| process 1 MiB | 68-71 | 74-75 | 71-72 |

`--batch` still overrides up to 128.

## Results

A/B with explicit `--batch` (10 M messages, three runs, median):

| Shape | before | after | change |
| --- | --- | --- | --- |
| 64 B, batch 64 | 129.4 M/s | 139.7 M/s | +8.0% |
| 64 B, batch 32 | 106.7 M/s | 117.0 M/s | +9.6% |
| 4 KiB, batch 64 | 79.3 M/s | 83.0 M/s | +4.7% |

Median instruction counts for the same runs: 64 B batch 32 617 M -> 561 M
(-9.1%), 4 KiB batch 64 864 M -> 826 M (-4.4%). The 64 B batch-64 instruction
counts are dominated by host-load spin/retry variance and are not a reliable
signal; the wall-clock medians and the batch-32 instruction drop are.

Final matrix with the new defaults (median of three, `raw-final-2026-11-08-batch64.txt`):

| Shape | 1 B | 64 B | 4 KiB | 1 MiB |
| --- | --- | --- | --- | --- |
| in-process throughput | 133.7 | 138.9 | 84.7 | 82.4 |
| cross-process throughput | 140.3 | 140.3 | 85.7 | 79.7 |

MPMC 2x2 medians were 75.0 / 69.7 / 53.3 M/s for 64 B / 4 KiB / 1 MiB in the
same session. A same-session A/B against the pre-change binary showed no MPMC
regression (64 B 85.6 vs 85.2 M/s, 4 KiB 75.6 vs 77.5 M/s); the MPMC numbers
are more sensitive to host load than the SPSC shapes.

## Rejected

A producer return ring plus a consumer-local `free_tail` cache removed the
remaining consumer free-list load and the lock CAS entirely. It measured within
noise of the simpler lock move (64 B batch 64 medians 133.4 vs 133.4 M/s; batch
32 98.1 vs 99.4 M/s) and added an ABI field pair, a second release path and a
cache-invalidation invariant for public `releaseBlocks` callers. It was
reverted; the rebuilt binary was byte-identical to the lock-move binary.

## Raw output

- `raw-free-lock-ab-2026-11-08.txt`: alternating before/after A/B with
  instruction counts.
- `raw-final-2026-11-08-batch64.txt`: full throughput matrix with the new
  defaults.
