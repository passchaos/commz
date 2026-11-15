# commz vs iceoryx2 on macOS — 2026-11-15

This is a same-host, same-shape smoke comparison, not a general claim of
superiority.

## Host and versions

- macOS 26.6.2 (aarch64), 18 logical CPUs, shared developer machine.
- commz worktree: 2026-11-15 optimization pass, `zig build` ReleaseFast
  benchmark.
- iceoryx2: `eclipse-iceoryx/iceoryx2` at `bca7c77`, shallow clone, built with
  `cargo build --release`.

## Required local patches

iceoryx2's own `benchmark-publish-subscribe` panics on this macOS host in
`iceoryx2-bb/posix/src/thread.rs:416` when `--cpu-core-participant-*` is used
(`self.affinity[number_of_cores..]` with 18 cores and a 16-entry affinity
slice). The benchmark's `.affinity(...)` and `.priority(255)` calls were removed
from the temporary checkout. The cross-process harness
(`harness/iceoryx2-proc-bench`) uses `sched_setaffinity`, which does not exist
on macOS; its `pin()` was made a no-op.

commz's benchmark prints `CPUs 2/4` but macOS does not guarantee the requested
affinity either. Both implementations therefore ran unpinned.

## Commands

```sh
# commz, same-process two-thread ping-pong
./zig-out/bin/commz-ipc-bench --payload 64 --iterations 1000000 --warmup 10000 --total-timing
./zig-out/bin/commz-ipc-bench --payload 4096 --iterations 300000 --warmup 5000 --total-timing
./zig-out/bin/commz-ipc-bench --payload 1048576 --iterations 30000 --warmup 1000 --total-timing

# commz, real process boundary (fork + SCM_RIGHTS)
./zig-out/bin/commz-ipc-bench --processes --payload 64 --iterations 500000 --warmup 1000
./zig-out/bin/commz-ipc-bench --processes --payload 4096 --iterations 200000 --warmup 1000
./zig-out/bin/commz-ipc-bench --processes --payload 1048576 --iterations 20000 --warmup 1000

# iceoryx2, same-process two-thread ping-pong
./target/release/benchmark-publish-subscribe --bench-local --payload-size 64 --iterations 1000000
./target/release/benchmark-publish-subscribe --bench-local --payload-size 4096 --iterations 300000
./target/release/benchmark-publish-subscribe --bench-local --payload-size 1048576 --iterations 30000

# iceoryx2, cross-process harness
./target/release/iceoryx2-proc-bench --payload 64 --iterations 500000 --cpu 2
./target/release/iceoryx2-proc-bench --payload 4096 --iterations 200000 --cpu 2
./target/release/iceoryx2-proc-bench --payload 1048576 --iterations 20000 --cpu 2
```

## Results (one-way latency, ns)

| Shape | commz | iceoryx2 | commz advantage |
| --- | ---: | ---: | ---: |
| same process, 64 B | 101-106 (median 105) | `local` 291-501 (median 320); `ipc` 297 | ~3.0x vs `local` |
| same process, 4 KiB | 126 | `local` 354; `ipc` 586 | ~2.8x vs `local` |
| same process, 1 MiB | 134 | `local` 376; `ipc` 519 | ~2.8x vs `local` |
| cross process, 64 B | 122-161 (median 130) | 275-349 (median 297) | ~2.3x |
| cross process, 4 KiB | 146 | 359 | ~2.5x |
| cross process, 1 MiB | 194 | 404 | ~2.1x |

Cross-process delivered throughput at 64 B:

```text
iceoryx2-proc ipc throughput payload=64 sent=2000000 seconds=0.354648 msgs_per_sec=5639395
commz process-throughput payload=64 iterations=2000000 elapsed=12.604ms msgs/s=158.680M
```

## Raw samples

iceoryx2 same-process `local`, 64 B (three runs):

```text
Latency: 501 ns
Latency: 320 ns
Latency: 291 ns
```

commz same-process, 64 B (three runs):

```text
oneway_avg=106ns
oneway_avg=101ns
oneway_avg=105ns
```

iceoryx2 cross-process, 64 B (three runs):

```text
oneway_avg=349ns
oneway_avg=275ns
oneway_avg=297ns
```

commz cross-process, 64 B (three runs):

```text
oneway_avg=130ns
oneway_avg=161ns
oneway_avg=122ns
```

## Caveats

- The host is shared and unpinned; absolute values move between runs. Medians
  and ranges are reported instead of a single best run.
- iceoryx2 required the affinity/priority patch described above. That removes a
  scheduling optimization iceoryx2 would normally request on Linux, but macOS
  cannot apply it either.
- commz's 64 B same-process path uses the direct single-block handoff; the
  general ring path is slower. iceoryx2's `local` service is the closest
  same-process shape; `ipc` is its inter-process-capable service.
- commz's per-iteration clock resolution on macOS is too coarse for p50/p99, so
  latency uses `--total-timing`.
- This is a 1:1 publish-subscribe microbenchmark. It does not establish feature
  parity, fan-out parity, MPMC scaling or long-running stability.
