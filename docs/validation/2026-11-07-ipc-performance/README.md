# 2026-11-07 IPC performance validation

## Consolidated results (2026-11-08)

All numbers below are from `raw-final-2026-11-08.txt` (CPUs 4/6, `powersave`,
shared host; the direct/throughput/RPC paths are described in
`direct-handoff.md`, `flat-free-list.md`, `rpc-metadata.md`,
`cached-ring.md`, `inline-batch.md`, `free-lock-placement.md`,
`take-fusion.md` and `generation-array.md`).

The same-host iceoryx2 comparison, including commz's general ring path and the
`track_stats = true` path, is in `iceoryx2-fair-comparison.md`. That document
now uses total-loop timing and a dedicated `ReleaseFast` commz module; an
earlier version measured a Debug library because `zig build bench` did not
install a release build. Corrected result: the **direct** single-block path is
3.4-4.5x faster than iceoryx2 `ipc`; the **general ring path** is 1.23-1.28x
faster than iceoryx2 `ipc` and 1.12-1.15x faster than iceoryx2 `local`;
cross-process it is 1.42-1.46x faster. `track_stats` costs 0-10% on the ring,
not the previously reported 18%. commz's batched throughput is a separate
strength that iceoryx2's ping-pong benchmark does not measure, and iceoryx2
offers broader dynamic service features.

| Shape | Result |
| --- | --- |
| ping-pong one-way, total-loop timing (1 B / 64 B / 4 KiB / 1 MiB) | 68 / 69 / 77 / 90 ns direct; 244 / 241 / 240 / 246 ns ring |
| throughput (1 B / 64 B / 4 KiB / 1 MiB) | 158.1 / 157.9 / 155.5 / 118.6 M msgs/s |
| cross-process throughput (1 B / 64 B / 4 KiB / 1 MiB) | ~156 / 161.4 / 154.8 / 105.2 M msgs/s |
| multiprocess ping-pong 64 B | 104 ns one-way avg (92 ns p50) |
| MPMC 2x2 / 4x4 64 B | 68.6 / 98.1 M msgs/s |
| MPMC 2x2 / 4x4 4 KiB | 72.3 / 98.2 M msgs/s |
| MPMC 2x2 / 4x4 1 MiB | 60.0 / 76.5 M msgs/s |
| RPC loan (1 B / 64 B / 4 KiB) | 155 / 177 / 162 ns one-way |
| RPC copy (1 B / 64 B / 4 KiB) | 254 / 261 / 812 ns one-way |

The throughput and MPMC rows are alternating A/B medians from
`raw-generation-array-ab-2026-11-08.txt` (1 B cross-process is a separate
three-run check); the ping-pong and RPC rows are from the earlier, quieter
runs cited by the sections below.

## 2026-11-08 update: exact block sizes and fan-out fast path

`Arena.blockIndex` now uses a reciprocal multiply for non-power-of-two block
sizes. Valid block offsets are exact multiples of the stride, so the multiply
is exact. Exact 64-byte-aligned blocks halve the segment for large payloads:
4 KiB uses 4160 B instead of 8192 B, 1 MiB uses 1048640 B instead of 2 MiB.
Interleaved A/B with `--exact-blocks` is neutral (4 KiB 243 vs 243 ns, 1 MiB
238 vs 237 ns), so the memory saving no longer costs latency.

Fan-out topics can now use compact per-subscriber SPSC rings when
`subscriber_overflow` is `drop_newest`/`block`; the publisher writes one
handle per subscriber instead of a full ring entry. Measured publish-to-all
p50 (64 B, 2/4 subscribers): 582/729 ns compact vs 568/777 ns generic in an
interleaved A/B. The compact path is selected only when the publisher never
has to evict from a subscriber ring.

Fan-out delivery also pre-retains one reference per subscriber except the
last before publishing to any of them, and transfers the loan reference to
the last subscriber. This removes one atomic RMW per publish while keeping
the invariant that a fast subscriber cannot free the block before all
subscribers have a reference. Interleaved A/B p50: 543/692 ns with the
prepaid scheme vs 582/729 ns for the retain-all-then-release version; a 1 M
iteration stress run completed without errors. The publisher also caches the
per-slot `Ring` views for the current subscriber snapshot instead of rebuilding
them on every publish (interleaved A/B ~2-3% lower p50 at 2/4 subscribers).

`--exact-blocks` now applies to the throughput, MPMC and RPC benchmark modes as
well. The exact-block A/B is neutral-to-better across 1 MiB throughput, 4 KiB
throughput, MPMC 2x2 and 4 KiB RPC, while halving large-payload memory.

Fan-out batch publish pushes a whole batch into each compact subscriber ring
with one head store per subscriber, and marks each block published before
adding the N-1 non-loan references with one atomic add per sample. The
previous version fell back to per-loan publish because the reservation ran
before the block was published; the fixed trusted path is a large win.
Fan-out delivered throughput at 64 B (batch 64, 2 M messages, interleaved
medians): 2 subscribers 5.6 -> 19.8 M msgs/s, 4 subscribers 4.0 -> 16.6 M
msgs/s. A 5 M message run at 4 subscribers sustained 16.1 M msgs/s; 4 KiB
sustained 13.7 M msgs/s. The fused non-flat `allocBatchLoans` path added
another ~3% at 2 subscribers and was neutral at 4. The per-sample fan-out
latency path is unchanged (p50 557/714 ns at 2/4 subscribers after 1 M
iterations).

The non-trusted `publishBatch` entry point now uses the same compact fan-out
batch path after validating the batch prefix (loan state, length, block
pointer/state); any validation failure falls back to per-loan publish so the
per-sample outcome and errors are unchanged. `publishBatchTrusted` no longer
requires `no_stats` on compact fan-out topics. Interleaved A/B, 2 M messages,
batch 64, median of three (CPUs 4/6): 2 subscribers trusted 20.0 M vs validated
19.7 M msgs/s; 4 subscribers trusted 14.7 M vs validated 14.5 M msgs/s. The
validated path is within run-to-run noise of the trusted path, and ordinary
`publishBatch` moves from the old per-loan fallback (5.6/4.0 M msgs/s) to
~19.7/14.5 M. `--fanout-untrusted` selects the validated path in the bench.

Fan-out reference reservation no longer uses a locked read-modify-write: the
published block is still exclusively owned by the loan until the ring head
stores, so the publisher sets the subscriber reference count directly. This
covers both the batch path and single-sample `publishFanout`. Six interleaved
A/B pairs at 4 subscribers (5 M messages, batch 64) improved from
14.5-14.9 M to 16.1-16.6 M msgs/s (+10-11%) with every pair improving; 2
subscribers moved from a ~18.9 M to a ~20.6 M median in a noisier run. Fan-out
latency p50 at 2 subscribers improved ~2-3% (583 -> 568 ns); the 4-subscriber
latency stayed within run-to-run noise.

## 2026-11-08 update: free-list lock placement and batch 64

`perf annotate` on the 64 B throughput shape showed the consumer's free-list
push stalling on the `free_lock` CAS (61.6% of `pushFreeEntries` samples) and
on the producer-owned `free_head` guard load (21.8%). The lock shared a cache
line with `free_tail`, which the producer loads every allocation batch.

- `free_lock` moved to the consumer-owned ring-tail line, so the CAS is a local
  L1 hit in steady state.
- The consumer push no longer loads `free_head`; the producer validates the
  free-list occupancy when it pops and drops the oldest entries on corruption.
- ABI minor is now 9.
- The throughput/process-throughput default batch moved from 32 to 64 for
  payloads up to 64 KiB (the 256-block 1 MiB ring keeps 32).

Alternating A/B (10 M messages, median of three): 64 B batch 64 129.4 ->
139.7 M/s (+8.0%), 64 B batch 32 106.7 -> 117.0 M/s (+9.6%), 4 KiB batch 64
79.3 -> 83.0 M/s (+4.7%). Median instruction counts fell 9.1% at 64 B batch 32
and 4.4% at 4 KiB. A producer-return-ring plus cached-tail variant measured
within noise and was reverted as unnecessary complexity. Details and raw
output: `free-lock-placement.md`, `raw-free-lock-ab-2026-11-08.txt`.

## 2026-11-08 update: fused compact take

`perf annotate` on the 64 B throughput shape showed ~35% of `takeBatch` cycles
in the intermediate `MessageHandle` copy: the generic path popped the ring into
a 24-byte handle array and a timestamp array, then converted that into
`Received` in a second pass. Compact rings are block-only and carry no
timestamps, so the intermediate arrays are unnecessary.

`takeBatch` now sends compact rings that do not use the multi-KiB header
prefetch path to `takeCompactBatch`, which reads each handle from the ring slot
and builds the `Received` in one loop. The 4-64 KiB prefetch path keeps the
handle array because it prefetches block headers ahead.

Alternating A/B medians: 1 B 139.2 -> 155.9 M/s (+12.0%), 64 B 138.5 ->
151.9 M/s (+9.6%), 1 MiB 81.4 -> 90.2 M/s (+10.7%) in-process; cross-process
1 B +10.3%, 64 B +10.0%, 1 MiB +3.4%. The 4 KiB control (prefetch path
unchanged) stayed flat. The same fusion now covers block-only MPMC rings
without timestamps or header prefetch (`takeMpmcBatch`): 2x2/4x4 64 B
+5.2%/+4.9%, 1 MiB +8.2%/+3.4%, 4 KiB control flat. Details:
`take-fusion.md`, `raw-take-fusion-ab-2026-11-08.txt`,
`raw-mpmc-fusion-ab-2026-11-08.txt`.

## 2026-11-08 update: contiguous flat generation array

`perf annotate` on 4 KiB `releaseBatch` showed 73.5% of cycles waiting on the
block-header generation load: headers are 8 KiB apart for 4 KiB payloads, so a
64-sample batch touches 512 KiB of them and many lines are evicted before
release.

- A contiguous `u32` generation array now lives after the data region (data
  offset unchanged), recorded by `SegmentHeader.generation_offset`. ABI minor
  is 10.
- Flat **SPSC** topics validate and bump generations in the array; release no
  longer touches block headers. The free-list entry already carries the
  generation, so allocation is unchanged.
- Flat **MPMC** keeps per-block header generations: a packed array false-shares
  between consumer cores (measured 15-27% regression at 4x4).
- Flat SPSC topics disable block-header prefetching because validation no
  longer reads headers; 4-64 KiB flat SPSC now uses the fused compact take.

Alternating A/B medians: in-process 64 B +2.4%, 4 KiB **+89.5%**, 1 MiB
**+38.4%**; cross-process 64 B +3.4%, 4 KiB **+85.6%**, 1 MiB **+21.7%**. Quiet
1 B runs were +3.2%. MPMC moved -0.5% to -5.5%, within host noise but
consistently slightly negative. A cache-line-padded MPMC array was tried and
rejected: SPSC 4 KiB fell 11-17% and MPMC 4x4 4 KiB was flat to -6.5%, so MPMC
keeps per-block header generations. Release-time header prefetching was also
neutral and reverted. Details: `generation-array.md`,
`raw-generation-array-ab-2026-11-08.txt`,
`raw-padded-generation-rejected-2026-11-08.txt`.

Long-run stability: the same build completed 20 M SPSC 64 B messages (104.8
M/s), 10 M 4 KiB messages (71.7 M/s), 2 M 1 MiB messages (65.6 M/s), 10 M MPMC
4x4 64 B messages (78.3 M/s on a host at load 14), 5 M RPC loan calls (163 ns
one-way) and 10 M cross-process 64 B messages (115.9 M/s) without errors or
hangs. A full re-run of the current build is recorded in
`raw-final-validation.txt`; earlier passes are appended to
`raw-final-2026-11-08.txt`.

## 2026-11-08 update: block-only batches and cached-index SPSC ring

Two changes lifted the block-backed throughput paths:

- `Publisher.publishBatch` now always pushes loans through the block-only ring
  writer, which stores only the timestamp and handle per slot instead of a full
  `RingEntry` (kind/flags/length/inline bytes). Topics that also publish inline
  samples clear the slot metadata (`kind`, `flags`, `length`) so a reused slot
  is never misread as an inline sample.
- Block-only SPSC topics (`inline_max_bytes == 0`, `keep_all`, overflow other
  than `drop_oldest`) use the cached-index ring: the producer caches the
  consumer tail and the consumer caches the producer head, so slots carry no
  per-slot sequence word. Inline-capable topics keep the sequence ring because
  the single-message inline path is faster without the extra cache bookkeeping.

Measured effect on the same host (`--throughput`, CPUs 4/6):

| Payload | before | after |
| --- | --- | --- |
| 64 B | ~46.6 M/s | ~104.9 M/s |
| 4 KiB | ~39.4 M/s | ~77.0 M/s |
| 1 B block-backed | ~19.0 M/s | ~104.2 M/s (inline path ~27.9) |
| 1 MiB | ~16.0 M/s | ~71.4 M/s (256-block ring, batch 32) |

Cross-process throughput moved from ~50.1/41.9/19.0 M/s (64 B / 4 KiB / 1 B) to
~71.6/61.8/27.3 M/s. The A/B methodology and the cached-ring tradeoff (neutral
at 64 B, +5-20% at 4 KiB, ~8% fewer instructions) are recorded in
`cached-ring.md` and `raw-cached-ring.txt`.

The inline path gained from batched publish/take: `publishSliceBatch` pushes
up to 64 inline entries per ring update and `takeBatch` converts a mixed entry
batch in one pass, pointing each inline payload at its own subscriber-owned
entry (A/B 18.9 -> 28.3 M/s in-process, 19.0 -> 29.1 M/s cross-process;
`inline-batch.md`, `raw-inline-batch.txt`). For throughput, block-backed 1 B is
much faster than the inline path (~94 M/s vs ~28 M/s), so the benchmark now
defaults to `--inline 0`; inline remains useful when a non-direct topic wants
to avoid block allocation.

Flat-topic release is also fused: `Received.releaseBatch` bumps the block
generation/state and collects the packed free-list entries in the same pass,
instead of first gathering block pointers and handles into temporary arrays.
Instruction counts dropped ~5% (64 B 843M -> 802M, 4 KiB 853M -> 812M for 4 M
messages) and back-to-back 4 KiB runs improved ~13% under load (45-47 ->
52-66 M/s). Block batches also skip the slot timestamp store/read when the QoS
has no lifespan/deadline/liveness lease.

Hot-loop invariant hoisting also mattered: `publishBatch` and `takeBatch` now
load the segment flags, cached-ring mode, payload capacity, `check_state` and
lifespan once per batch instead of per sample. The compiler was not hoisting
the shared-memory `flags` load out of the loop. Instruction counts dropped
~9-10% (64 B 792M -> 715M, 4 KiB 811M -> 738M for 4 M messages) and wall clock
improved ~6% (64 B 90.5 -> 95.6 M/s, 4 KiB 68.5 -> 72.4 M/s in alternating
runs). Batch producers with a common payload length can also use
`Publisher.loanBatchSized`, which writes the length during allocation and
skips a per-loan `setLength` (64 B producer instructions dropped another ~5%;
wall clock was neutral within noise). Loans from those batch allocators can go
through `Publisher.publishBatchTrusted`, which skips the per-loan state/length
validation on the flat, statistics-disabled path (3.5-4.8% fewer instructions;
wall clock neutral within host noise; the caller must not mutate or republish
the loans).

Multi-KiB blocks also prefetch their block headers. The block stride (8 KiB
for 4 KiB payloads) defeats the hardware prefetcher, so the consumer issues
`@prefetch` four samples ahead when `block_size` is 4-64 KiB; small blocks keep
the original loop because the extra instruction costs more than it saves.
Alternating A/B: 4 KiB 72.2 -> 77.4 M/s in-process and 72.2 -> 76.5 M/s
cross-process; 64 B was ~2% lower (branch/code-layout overhead). See
`raw-block-prefetch.txt`.

MPMC batches grew to 128 samples (32 above 64 KiB) and the library's batch cap
is now 128: the reservation CAS is per batch, so doubling from 64 to 128 moved
64 B 2x2/4x4 to ~75/90 M/s and 4 KiB to ~73/91 M/s (from ~71/94 and ~65/89 at
batch 64, and ~61/78 and ~60/76 at batch 32). The SPSC/process default later
moved to batch 64 for payloads up to 64 KiB after the free-list lock fix; see
the update above. The large-payload SPSC/cross-process batch moved from 16 to
32 with the 128-block ring (+7-9% at 1 MiB).

MPMC block batches also bypass the generic `Entry` path: `tryPushBlockBatch`
and `tryPopBlockBatch` reserve a run with one head/tail CAS and write/read only
timestamp+handle+seq. Instruction counts for 2 M messages dropped 13-15%
(64 B 2x2 648M -> 548M, 4x4 723M -> 614M; 4 KiB 2x2 659M -> 564M, 4x4 705M ->
615M); alternating wall-clock runs improved ~3-8% on the 4x4 and 2x2 shapes
(2x2 64 B 54.0 -> 58.4 M/s in a six-round run), with the host load dominating
absolute numbers.

Buffer depth and batch size, not the library, limited the throughput shapes:
raising the 1 MiB block count from 8 to 256 (512 MiB of buffering) and the
batch from 4 to 32 moved SPSC 15.7 -> 63.4 M/s, cross-process 16.5 -> 62.1 M/s,
and MPMC 2x2/4x4 9.6/8.1 -> 52.9/64.1 M/s (128 blocks is a lighter option at
256 MiB: ~60 SPSC, ~50/37 MPMC; 64 blocks at 128 MiB is lower still). For
small payloads, 1024 blocks beat 256 (64 B 72.3 -> 92.3 M/s, cross-process
71.6 -> 93.6 M/s, MPMC 2x2 54.6 -> 74.2 M/s); 2048 was flat. The benchmark now
uses 1024 blocks up to 64 KiB and 256 blocks above it; applications should size
`block_count` to the desired in-flight depth.

Transparent huge pages were also tested: pre-faulting the 4 KiB / 1024-block
segment and calling `MADV_COLLAPSE` left throughput unchanged (median ~70.2 vs
~70.5 M/s across alternating runs), so the library keeps only the advisory
`MADV_HUGEPAGE`; this shape is not TLB-bound. See `raw-thp-4k.txt`.

RPC deadline handling uses `CLOCK_MONOTONIC_COARSE` on both sides when the
deadline is more than 8 ms away (a conservative bound on the coarse clock's
lag) and falls back to the exact monotonic clock near the boundary. On the
client, `deadlineAfter` and `remainingUntil` avoid two exact clock reads per
call for large timeouts; on the server, expired requests are rejected without
an exact read. Timeouts of 16 ms or less always use the exact clock, and the
slack for larger timeouts is bounded by 8 ms. The sequential RPC A/B
(`--rpc --rpc-loan --rpc-seq`, 64 B) moved from 164-171 ns to 139-153 ns round
trip (~14%); the server-only step was 172-175 -> 164-168 ns. See
`raw-rpc-deadline.txt`.

RPC request ids now use a plain counter instead of an atomic RMW: the
request/reply topics are SPSC, so a `Client` is single-threaded like its
`Publisher`. Sequential RPC 64 B moved from ~140.5 to ~135.5 ns round trip
(~3.6%); the two-thread loan path also settled into its faster mode. See
`raw-rpc-request-id.txt`.

## 2026-11-08 update: compact cached SPSC ring

Block-only cached SPSC topics whose QoS does not consume timestamps now pack
two 24-byte handles into each 64-byte ring slot (`abi.Flags.compact_ring`). The
logical head/tail count handles, so the ring's logical capacity doubles while
the physical segment layout is unchanged; the single-entry and batch paths
write/read only the handle and synthesize `kind = data`, `flags = 0`,
`timestamp = 0`. `Topic.attach` rejects a timestamp-consuming QoS on a compact
segment, and the ABI minor moved to 8 so older builds reject the new segments.

Alternating A/B against the same tree without compact slots:

| Shape | before | after |
| --- | --- | --- |
| SPSC 64 B | 86-91 M/s | **105-108 M/s** |
| SPSC 1 B block-backed | 90-95 M/s | **104-107 M/s** |
| SPSC 1 MiB | 57-62 M/s | **68-72 M/s** |
| cross-process 64 B | 71-91 M/s | **83-119 M/s** |
| cross-process 1 MiB | 57-66 M/s | **74-75 M/s** |
| SPSC 4 KiB | ~72 M/s | ~72 M/s (neutral) |

The 4 KiB shape is block-header-limited (the consumer already prefetches block
headers), so halving the ring lines does not move it. Design and caveats:
`compact-ring.md`; A/B output: `raw-compact-ring.txt`; a full re-run of the
compact build (ping-pong, throughput, cross-process, MPMC and RPC) is in
`raw-final-compact-validation.txt`.

## 2026-11-08 update: direct single-block handoff

The latency numbers in this file were measured before the direct handoff path.
That change bypasses the ring for `spsc` + single-block + `keep_all`/`block`
topics and moves the handoff to the block header alone. It cut block-backed
ping-pong one-way latency from ~236-241 ns to ~85-90 ns and the minimal RPC
loan path from ~428-445 ns to ~265-302 ns. See `direct-handoff.md` and
`raw-direct-handoff.txt` for the design, the new matrix, and caveats. The
sections below are kept as the pre-change baseline and for the iceoryx2
comparison shape.

## Scope

Local two-thread IPC ping-pong over two commz topics, compared with iceoryx2's
publish-subscribe benchmark on the same host.

## Environment

- Intel Core i9-13900K, 32 logical CPUs.
- `powersave` governor; observed ~3.6 GHz during the run.
- CPU pinning: participant 1 on CPU 2, participant 2 on CPU 4.
- Zig 0.16.0, `ReleaseFast` benchmark build.
- iceoryx2 checkout: `/home/passchaos/Work/iceoryx2`.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig build bench

cd /home/passchaos/Work/iceoryx2
cargo build --release -p benchmark-publish-subscribe
./target/release/benchmark-publish-subscribe \
  --bench-ipc --payload-size 64 --iterations 2000000 \
  --cpu-core-participant-1 2 --cpu-core-participant-2 4
```

## commz ping-pong output (latest)

```text
commz local IPC ping-pong benchmark (2 threads, CPUs 2/4)
payload=      1B iterations=  2000000 avg=   423ns p50=   419ns p99=   531ns p999=  44263ns oneway_avg=   211ns oneway_p50=   209ns oneway_p99=   265ns throughput=  2.364 Mroundtrips/s
payload=     64B iterations=  2000000 avg=   425ns p50=   421ns p99=   535ns p999=  28260ns oneway_avg=   212ns oneway_p50=   210ns oneway_p99=   267ns throughput=  2.353 Mroundtrips/s
payload=   4096B iterations=   500000 avg=   411ns p50=   411ns p99=   497ns p999=  28868ns oneway_avg=   205ns oneway_p50=   205ns oneway_p99=   248ns throughput=  2.433 Mroundtrips/s
payload=1048576B iterations=    50000 avg=   378ns p50=   368ns p99=   477ns p999=  11206ns oneway_avg=   189ns oneway_p50=   184ns oneway_p99=   238ns throughput=  2.646 Mroundtrips/s
```

## Inline small messages

`Topic.publishSlice` stores payloads up to `inline_max_bytes` directly in the
ring slot (no arena block). The benchmark defaults to `--inline 32`:

```text
payload=      1B inline=32  oneway_avg=139ns oneway_p50=136ns oneway_p99=170ns
payload=     64B inline=32  oneway_avg=241ns oneway_p50=241ns oneway_p99=281ns
payload=   4096B inline=32  oneway_avg=239ns oneway_p50=240ns oneway_p99=274ns
payload=1048576B inline=32  oneway_avg=236ns oneway_p50=236ns oneway_p99=271ns
```

Inline vs block comparison (1M iterations):

```text
payload   inline one-way   block one-way
1 B       136 ns           237 ns
8 B       135 ns           223 ns
16 B      133 ns           240 ns
32 B      138 ns           234 ns
```

Inline is capped at 32 B so the sequence word and payload share one 64 B cache
line. Inline wins up to 32 B; 64 B and larger stay block-backed because the
inline copy loses to zero-copy block reads. Use `--inline 0` to disable inline.

## Multi-process ping-pong

```text
multiprocess payload=      1B iterations=   500000 avg=   456ns p50=   453ns p99=   509ns oneway_avg=   228ns
multiprocess payload=     64B iterations=   500000 avg=   451ns p50=   453ns p99=   542ns oneway_avg=   225ns
multiprocess payload=   4096B iterations=   200000 avg=   428ns p50=   429ns p99=   500ns oneway_avg=   214ns
multiprocess payload=1048576B iterations=    20000 avg=   402ns p50=   399ns p99=   470ns oneway_avg=   201ns
```

## Throughput

Median of five runs:

| Payload | messages/s | logical payload throughput |
| --- | --- | --- |
| 1 B | 30.0 M/s | inline path |
| 64 B | 15.0 M/s | 915 MiB/s |
| 4 KiB | 15.7 M/s | 60.1 GiB/s |
| 1 MiB | 7.45 M/s | zero-copy handoff |

The producer uses `loanBatch`/`publishBatch` for payloads up to 256 B and
per-message loan/publish for larger payloads. The consumer uses
`takeBatch`/`releaseBatch`; batch release pushes all freed blocks with one
free-list CAS. The 1 MiB `MB/s` number is logical payload handoff throughput
for a zero-copy path, not memory bandwidth. Run-to-run variance is 5-20%; the
best observed 4 KiB run was ~16.5 M/s.

## Cross-process throughput

```text
process-throughput payload=      1B iterations=  1000000 elapsed=   44.067ms msgs/s=  22.693M
process-throughput payload=     64B iterations=  1000000 elapsed=   54.147ms msgs/s=  18.468M
process-throughput payload=   4096B iterations=   500000 elapsed=   24.584ms msgs/s=  20.339M
```

The parent creates the segment and consumes; the forked child attaches it and
produces. Both use batch loan/publish and take/release.

## MPMC throughput

```text
mpmc producers=2 consumers=2 payload=     64B iterations=  1000000 elapsed=  101.467ms msgs/s=   9.855M
mpmc producers=4 consumers=4 payload=     64B iterations=  1000000 elapsed=  101.293ms msgs/s=   9.872M
mpmc producers=2 consumers=2 payload=   4096B iterations=   500000 elapsed=   41.161ms msgs/s=  12.147M
mpmc producers=4 consumers=4 payload=   4096B iterations=   500000 elapsed=   51.540ms msgs/s=   9.701M
mpmc producers=2 consumers=2 payload=1048576B iterations=    50000 elapsed=   13.316ms msgs/s=   3.755M
```

The MPMC path uses reservation-based batch push/pop and a tagged free-list head
(16-bit ABA tag + 48-bit offset). Batch reservations cut head/tail CAS traffic
by the batch size; the remaining gap to SPSC is mostly free-list and ring
contention.

## Minimal RPC

```text
rpc copy=false loan=true  payload=      1B iterations=   500000 avg=   856ns p50=   855ns p99=   951ns p999=  29990ns oneway_avg=   428ns
rpc copy=false loan=true  payload=     64B iterations=   500000 avg=   868ns p50=   869ns p99=   956ns p999=  25778ns oneway_avg=   434ns
rpc copy=false loan=true  payload=   4096B iterations=   500000 avg=   891ns p50=   888ns p99=   993ns p999=  35078ns oneway_avg=   445ns

rpc copy=false loan=false payload=      1B iterations=   500000 avg=   875ns p50=   871ns p99=   959ns p999=  17360ns oneway_avg=   437ns
rpc copy=false loan=false payload=     64B iterations=   500000 avg=   910ns p50=   908ns p99=  1014ns p999=  29337ns oneway_avg=   455ns
rpc copy=false loan=false payload=   4096B iterations=   500000 avg=  1379ns p50=  1366ns p99=  1599ns p999=  24882ns oneway_avg=   689ns

rpc copy=true  loan=false payload=      1B iterations=   500000 avg=   939ns p50=   936ns p99=  1005ns p999=  22714ns oneway_avg=   469ns
rpc copy=true  loan=false payload=     64B iterations=   500000 avg=   910ns p50=   911ns p99=   976ns p999=  23057ns oneway_avg=   455ns
rpc copy=true  loan=false payload=   4096B iterations=   500000 avg=  1971ns p50=  1962ns p99=  2135ns p999=  20041ns oneway_avg=   985ns
```

`--rpc-loan` uses `Client.loanRequest` (request payload written directly in
shared memory) plus `receiveReplyView` (zero-copy reply). `--rpc` copies the
request but uses a zero-copy reply; `--rpc-copy` copies both. For 4 KiB,
removing both copies cuts one-way latency from ~985 ns to ~445 ns. RPC also
uses `takeSpinBlocking` with a 50 µs spin before futex/eventfd waiting; for
64 B this reduced p999 from ~1.26 ms to ~25 µs.

## iceoryx2 output

```text
iceoryx2::service::ipc::Service ::: Iterations: 2000000, Time: 1.208688381 s, Latency: 302 ns, Sample Size: 1
iceoryx2::service::ipc_threadsafe::Service ::: Iterations: 2000000, Time: 1.423297085 s, Latency: 355 ns, Sample Size: 1

iceoryx2::service::ipc::Service ::: Iterations: 2000000, Time: 1.298797828 s, Latency: 324 ns, Sample Size: 64
iceoryx2::service::ipc_threadsafe::Service ::: Iterations: 2000000, Time: 1.419049298 s, Latency: 354 ns, Sample Size: 64

iceoryx2::service::ipc::Service ::: Iterations: 500000, Time: 0.319246279 s, Latency: 319 ns, Sample Size: 4096
iceoryx2::service::ipc_threadsafe::Service ::: Iterations: 500000, Time: 0.369976624 s, Latency: 369 ns, Sample Size: 4096

iceoryx2::service::ipc::Service ::: Iterations: 50000, Time: 0.028532501 s, Latency: 285 ns, Sample Size: 1048576
iceoryx2::service::ipc_threadsafe::Service ::: Iterations: 50000, Time: 0.039815649 s, Latency: 398 ns, Sample Size: 1048576
```

## Repeated 64 B comparison

Three runs per implementation, 1,000,000 iterations each, before the final
commz optimization pass (cached layout + timestamp elision):

```text
commz one-way avg:   227 ns, 247 ns, 245 ns  (median 245 ns)
iceoryx2 ipc:        297 ns, 302 ns, 292 ns  (median 297 ns)
```

After the final pass, the commz 64 B ping-pong one-way average is 212 ns.
One additional iceoryx2 run reported 722 ns; it was treated as a
frequency/scheduler outlier and excluded from the median.

## Notes

- commz reports round-trip latency and derives one-way latency as
  round-trip / 2; iceoryx2 reports one-way latency directly.
- The benchmark uses the commz low-latency configuration: SPSC ring, one block
  per topic, statistics disabled, zero-copy payload, spin-wait before blocking.
- `p999` is noisy because of scheduler interrupts and CPU frequency changes.
- Run-to-run variance on this `powersave` host is roughly 5-10%; compare
  implementations back-to-back and prefer medians over single runs.
- This is a microbenchmark, not a general claim of superiority.
