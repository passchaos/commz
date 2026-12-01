# Chunked history and acknowledged-payload release

The starting checkpoint is 6d509e9. The reliable fragmented ping was the one
measured category where ddsz trailed both reference engines:

| 64 KiB ping p50 | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Best-effort | 42.5-43.9 us | 61.4-61.7 us | 49.1-51.1 us |
| Reliable | 89.9-92.7 us | 77.1-78.2 us | 54.6-55.2 us |

Every reliable writer copies each sample into history before transmitting it,
so the 64 KiB round trip paid that copy twice (ping and pong). The prior spare
buffer only helped KEEP_LAST depth 1, where each write trims the previous
sample. KEEP_ALL never trims during a benchmark run, so every write allocated.

## Step 1: chunk arena alone did not move the ping

`src/dds/history_arena.zig` packs history payloads into per-writer chunks
(64 KiB minimum, 16 samples per chunk target, 4 MiB cap). A payload is a bump
allocation inside the active chunk, and a chunk returns to a free list once
every sample it holds leaves history. `Sample.history_chunk` records the
owning chunk so the trim, lifespan and writer-deinit paths release the right
storage.

Measured with the same sweep that produced the checkpoint numbers:

| Reliable KEEP_ALL ping p50 | 64 KiB | 32744 B |
| --- | --- | --- |
| Before (per-sample allocation) | 90.1 / 92.3 us | 56.0 / 57.3 us |
| Chunk arena only | 90.1 / 92.3 us | 56.0 / 57.3 us |

No change, and peak RSS stayed at 223 MB for 188 MiB of writes. The allocator
was not the dominant cost. history-chunk-faults.zig isolates the components
(smp_allocator, 64 KiB, p50):

| Operation | p50 |
| --- | --- |
| Allocate + first touch (current path) | 25.7 us |
| Bump inside a preallocated arena, fresh pages | 31.2 us |
| Store into already-faulted memory | 13.3 us |

Mapping is a small part of the 25.7 us. First-touch page faults plus kernel
zeroing dominate, and KEEP_ALL keeps every sample live, so an arena cannot
reuse pages while history only grows. Chunking reduced syscalls but not the
work that mattered.

## Step 2: the reference engines retain very differently

Peak RSS while both processes handled 3000 samples of 64 KiB (188 MiB of
payload each) on the reliable ping:

| Engine | Peak RSS (ping / pong) | p50 |
| --- | --- | --- |
| CycloneDDS 0.10.5 | 9.3 / 9.3 MB | 54.9 us |
| FastDDS 3.6.2 | 3043.7 / 3043.7 MB | 79.0 us |
| ddsz before this change | 223.2 / 221.1 MB | 92.3 us |

Cyclone cannot be retaining 188 MiB of acknowledged payloads, yet its KEEP_ALL
writer is configured with the same `max_samples = 32768` as the other two. It
recycles history as acknowledgments arrive. FastDDS keeps (and largely
preallocates) the full resource limit.

## Step 3: release acknowledged payloads, keep the entries

`Participant.releaseAcknowledgedHistoryLocked` runs when an ACKNACK advances a
reader's `acked_through`. For a RELIABLE VOLATILE writer it computes the
minimum acknowledged sequence across all matched reliable readers and releases
the payload and inline QoS of every history sample at or below it. The rules:

- VOLATILE only. A TRANSIENT_LOCAL/TRANSIENT/PERSISTENT writer must keep
  history for late joiners, so its payloads are never released.
- Every matched reliable reader must have acknowledged. Best-effort readers
  never request repair and do not gate release.
- The history entry stays. KEEP_ALL resource accounting,
  `DATAWRITER_CACHE_STATUS.sample_count`, `wait_for_acknowledgments` and the
  blocking behavior of `write` are unchanged; only the backing bytes go away.
- Repair skips released samples. A released sample has
  `payload_released = true`, and `copySample` refuses to turn it into an empty
  DATA. This is defensive: release only happens above the minimum
  acknowledgment, so a repair request for a released sample cannot occur.
- `LocalWriter.release_cursor` makes the scan incremental: each ACK walks only
  the newly acknowledged entries. The cursor is adjusted when history is
  trimmed, compacted, or shortened by lifespan expiry.

With acknowledged payloads returning to the arena, the KEEP_ALL ping settles
at two live 1 MiB chunks and reuses their pages instead of faulting new ones.

## Results

Three runs per engine, 3000 samples of 65536 bytes, reliable KEEP_ALL,
history_chunks_probe.py, full data in history-chunks.json:

| Engine | p50 | p99 | Peak RSS |
| --- | --- | --- | --- |
| ddsz | 46.2 / 45.8 / 46.4 us | 72.6-123.6 us | 3.6-3.7 MB |
| FastDDS 3.6.2 | 78.7 / 78.5 / 78.4 us | 2115-2514 us | 3043.7 MB |
| CycloneDDS 0.10.5 | 52.9 / 52.7 / 54.4 us | 3964-7371 us | 9.1-9.3 MB |

ddsz now leads the fragmented reliable ping by about 15% over Cyclone and 41%
over FastDDS, with the lowest p99 of the three and a small fraction of the
FastDDS footprint. The fragment payload is sent with scatter/gather since
scatter-send.md, which removed the tx_buf copy from this path.

The reliable-versus-best-effort delta, which is the cost of the history copy,
collapsed at every payload size (ddsz, KEEP_ALL, 3000 samples):

| Payload | Best-effort p50 | Reliable p50 | Delta | Delta before |
| --- | --- | --- | --- | --- |
| 1024 B | 8.4 us | 8.6-8.9 us | +0.2-0.5 us | +2.7 us |
| 32744 B | 26.9-27.1 us | 36.1-36.1 us | +9.0-9.2 us | +25.9 us |
| 65536 B | 42.0-43.1 us | 45.1-45.5 us | +2.4-3.5 us | +50.7 us |

The remaining 2-4 us at 64 KiB is the history copy itself. The 32744-byte
case still pays the single-datagram tx_buf copy, which the scatter path does
not cover; extending scatter to unfragmented DATA is future work.

## Verification

- `zig build test` passes 517 unit tests with 2 skipped.
- `zig build test-all -j1` passes 730/732 with 2 skipped.
- `zig build test-loss -Doptimize=ReleaseFast` passes.
- `test-recovery`, `test-sample-recovery`, `test-fragment-recovery` and
  `test-fragment-repair` pass (73 tests).
- A new unit test covers the policy: volatile acknowledged payloads are
  released and their entries retained, a second reliable reader gates release,
  best-effort readers do not gate it, a recycled chunk backs the next payload,
  and TRANSIENT_LOCAL history keeps its payload.
- 64 KiB loss runs exercise repair while payloads are being released: reliable
  ping with `drop_every_n` 10/20/50 completes with `wrong: 0`; reliable pub/sub
  of 2000 samples with `drop_every_n` 10 and 20 delivers `lost: 0`,
  `duplicates: 0`.

The known KEEP_LAST depth 1 + reliable + 64 KiB pathology (about 1106 us,
driven by the repair loop) is unchanged and predates this work.

## Reproduce

    zig build protocol-bench -Doptimize=ReleaseFast
    python3 -B bench/protocol/evidence/history_chunks_probe.py
    (cd /tmp && zig run -O ReleaseFast /nav_env/project-z/ddsz/bench/protocol/evidence/history-chunk-faults.zig)
    zig build test-all -j1
    zig build test-loss -Doptimize=ReleaseFast
