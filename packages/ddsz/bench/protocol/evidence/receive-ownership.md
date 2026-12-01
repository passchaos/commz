# Receive ownership: one receiver at a time

The starting checkpoint is 8dfb88f. default-receive.md had already moved the
default receive path onto the application thread and measured p50 7.7/8.3 us
for best-effort/reliable ping. Two performance gaps remained: best-effort
bursts occasionally overflow the socket, and reliable bulk delivery is
bimodal (about 13 ms or 50-200 ms). Shared memory and data sharing stay
disabled; only the DDS/UDP protocol path is in scope.

## What the receiver actually costs

A 20000-sample batch burst is 625 datagrams of about 9.6 KiB, roughly 6 MiB of
payload and close to the 8 MiB effective socket buffer once skb accounting is
included. The sender completes the burst in 2.4-2.9 ms (about 8M samples/s)
while the receiver sustains about 2.6M samples/s, so the socket only survives
when the drain keeps up from the first millisecond.

Profiling the subscriber during a long burst (perf, 4999 Hz) attributes about
75% of samples to `LocalReader.takeInto` -> `Socket.recvMany`, i.e. the
recvmmsg syscall including the kernel copy and skb teardown. The remaining
user-space work per sample is the reader queue enqueue plus the take itself,
both serialized by the participant mutex.

## Two changes that did not survive measurement

Bounded multi-round draining: application_poll.receive was changed to keep
issuing recvmmsg while the socket stayed saturated (up to four rounds per
take), mirroring the reactor's drain loop. Unit tests passed after adapting
their batch-width expectations. backlog-share-ab.json and
receive-drain-ab.json then compared it against the committed binary over six
alternating rounds per mode. Best-effort losses were 4/6 runs with the change
versus 1/6 without, and reliable delivery was not better. The change was
reverted; its logs remain.

Backlog-crossing wakeup: the reader published an atomic queue depth and woke
the reactor when a queue crossed 64 undelivered samples, so a blocked poll set
would be rebuilt and share reception. backlog-wake-ab.json (ten rounds per
variant) measured best-effort medians of 11.0 vs 7.8 ms but reliable medians
of 23.4 vs 68.9 ms: the wake made reliable bulk delivery three times slower.
It was reverted as well.

Both failures point the same way: with a single receive core, two threads
receiving and consuming the same reader contend on the participant mutex and
the socket claim, and the contention costs more than the stall it prevents.

## The change that survived

backlog-share-ab2.json and receive-ownership-final.json compare the committed
8dfb88f binary (which let the reactor share reception once a reader queue
exceeded 64 samples) with the same source where that rule is removed. Ten
alternating rounds per mode:

| 20000-sample burst | Shared reception | Single receiver |
| --- | --- | --- |
| Best-effort median | 7.6 ms | 7.7 ms |
| Best-effort lossy runs | 1/10, 256 samples | 1/10, 1888 samples |
| Reliable median | 31.6 ms | 13.7 ms |
| Reliable median, repeat | 56.3 ms | 13.4 ms |

The rule is therefore removed, together with the atomic queue depth it needed.
Reception ownership is now the original lease: the application thread receives
while it is taking, and the reactor resumes the user sockets after one
millisecond of application inactivity. That single-receiver rule is what the
8 us ping path relies on; sharing broke it.

## Final measurements

receive-ownership-compare.json alternates the frozen b258202 binary and the
final binary sixty times with each library's own defaults.

| Default 256-byte ping | Before | Final |
| --- | --- | --- |
| Best-effort p50 / p99 median | 421.1 / 5898.3 us | 7.7 / 13.4 us |
| Reliable p50 / p99 median | 621.6 / 7368.3 us | 8.3 / 20.6 us |

| Default 20000-sample throughput | Before | Final |
| --- | --- | --- |
| Best-effort unbatched | 402.3k/s, 2 of 5 lossy | 453.2k/s, 0 of 5 lossy |
| Best-effort batch-32 | 1171.9k/s, 4 of 5 lossy | 1042.2k/s, 3 of 5 lossy |
| Reliable unbatched | 315.2k/s, complete | 323.5k/s, complete |
| Reliable batch-32 | 394.4k/s, complete | 1694.4k/s, complete |

Reliable batch-32 improves 4.3 times by median (50.9/15.0/52.2/50.7/27.6 ms
before versus 10.8/11.8/42.5/9.7/12.6 ms after). Best-effort batch is not
improved in this run and still loses samples in three of five attempts; those
observations are retained.

receive-ownership-three-engine.json keeps all 54 attempts: 51 pass and the
three FastDDS-to-FastDDS reliable batched cases fail their own acknowledgment
and delivery gates. ddsz passes all eighteen of its cases.

| Final 256-byte workload | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Best-effort ping p50 / p99 | 7.6–7.8 / 11.6–23.7 us | 24.4–24.8 / 27.4–580.9 us | 16.6–17.0 / 37.7–44.2 us |
| Reliable ping p50 / p99 | 8.1–8.4 / 20.4–21.5 us | 35.9–36.0 / 41.3–358.1 us | 16.2–16.5 / 53.3–361.6 us |
| Best-effort unbatched median | 454.4k/s, 0 lost | 148.3k/s, 4341–5284 lost | 276.9k/s, 0 lost |
| Best-effort batch-32 median | 1922.8k/s, 0–2944 lost | 176.3k/s, 1896–3415 lost | 574.0k/s, 0 lost |
| Reliable unbatched median | 327.4k/s, 0 lost | 127.5k/s, 0 lost | 133.3k/s, 0 lost |
| Reliable batch-32 median | 363.5k/s, 0 lost | 0 of 3 pass | 246.2k/s, 0 lost |

The complete Debug suite passes 506 unit and 211 integration tests with one
skipped, and test-loss passes under injected loss (receive-ownership-tests.log).

Best-effort burst loss is not solved: the receiver still drains slower than an
8M samples/s loopback burst, and the 8 MiB socket buffer only just covers the
burst. Reliable bulk delivery now completes at a single-receiver rate instead
of stalling behind shared reception. One host, one payload and the stated CPU
topology still do not prove overall DDS leadership, and every failed or slow
attempt remains in the reports.

Reproduce:

    zig build test-all -j1 --summary all
    zig build test-loss -Doptimize=ReleaseFast --summary all
    python3 -B bench/protocol/evidence/default-receive-compare.py /tmp/ownership.json 5
    python3 -B bench/protocol/benchmark.py --skip-build --repeats 3 --count 20000 --latency-count 500 --payloads 256 --output /tmp/ownership-three.json
