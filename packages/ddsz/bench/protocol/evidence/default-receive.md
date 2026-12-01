# Default receive path: same-thread ingress and handoff-aware spinning

The starting checkpoint is b258202. Its evidence (reactor-spin.md) had already
reduced reliable application-mode ping p99 from 217.6 us to 19.9 us, but the
*default* configuration still measured p50 421/621 us and p99 about 6.7 ms for
best-effort/reliable ping-pong. FastDDS 3.6.2 measured 24.8/36.3 us p50 and
CycloneDDS 0.10.5 16.8/16.3 us p50 on the same host, so the default path was
the largest remaining performance gap. Shared memory and data sharing stay
disabled; only the DDS/UDP protocol path is in scope.

## Where the default latency came from

default-mode-handoff.py runs ping-pong with independently selectable receive
modes on each process. All twenty attempts of the first probe pass their
original accounting gates:

| ping sender | pong receiver | p50 | p99 |
| --- | --- | --- | --- |
| reactor | reactor | 621.0–622.4 us | 6.33–7.38 ms |
| application | reactor | 219.2–220.0 us | 4.40–5.45 ms |
| reactor | application | 222.6–224.7 us | 4.39–5.45 ms |
| application | application | 8.22–8.43 us | 20.6–25.2 us |

Each reactor-side receive added roughly 200 us, exactly the configured
`spin_us`. default-mode-spin-0.json, -20.json and -200.json then showed the
dependency directly: p50 21.0–21.4 us at `spin_us = 0`, 61.7–62.2 us at 20 and
620.7–621.4 us at 200.

The cause was the event loop's idle spin. It reset its idle window whenever
`drainAll()` returned data, so it kept busy-polling for the whole `spin_us`
budget after every handoff, starving the polling consumer that shared the
receive CPU. A second defect hid the fix at first: datagrams that arrive while
the thread is blocked inside `step()` are consumed there, so `drainAll()`
reports nothing and the loop still believed it had just received data.
reactor-handoff-fix-spin-200.json retains that intermediate result: p50 fell
to 423.7–425.0 us, not to the 21 us floor.

reactor_loop.run now compares a datagram counter around the blocking step and
skips the idle spin whenever the step itself handed samples over. The probe
regression asserts that the step after a handoff performs zero spins, and the
loop still spins while genuinely idle. reactor-handoff-fix2-spin-200.json
measures 21.5–22.1 us p50 and 0.68–0.89 ms p99 at the original `spin_us = 200`,
with no benchmark configuration change.

## Why the default now receives on the application thread

The remaining default p99 is the kernel, not the library. wakeup_lat.c (kept
under evidence/) blocks one thread in recvfrom while a second thread on the
same CPU busy-spins and sends. Across five 2000-sample runs the floor is
p50 4.9–5.1 us but p99 0.35–3.5 ms and max 3.2–6.4 ms. A cross-thread handoff
on this host therefore cannot deliver a low tail while a consumer polls, no
matter how the reactor is scheduled.

Config.app_thread_data_poll is consequently enabled by default for unsecured
participants: `waitForData` and empty `take`/`takeInto` calls receive the user
unicast sockets on the calling thread, which removes the handoff entirely.
Reception grows adaptively from one to at most 32 datagrams per family and
uses 2 MiB of exclusive buffers; concurrent callers return without waiting.
Listener callbacks still run on the event thread, and the reactor resumes the
user sockets after 1 ms of application inactivity, so listener-only and
step()-driven applications behave as before. Setting the option to false
restores reactor-only reception; the reactor spin fix above still applies.

One further sharing rule was added here: while any reader queue held more
than 64 undelivered samples the reactor stopped yielding the user sockets so
both threads received. receive-ownership.md later measured that rule and
removed it; single-threaded reception is faster for bulk delivery.

New regressions cover the default being on, an explicit opt-out, and the
spin policy. The complete Debug suite passes 506 unit and 211 integration
tests with one skipped (default-receive-tests.log records the run before the
backlog rule; default-receive-final-tests.log records the final source), and
test-loss passes under injected loss.

## Final measurements

default-receive-compare-final.json alternates the frozen b258202 binary and
the final binary sixty times. Both run their own library defaults: the frozen
binary is reactor-only, the final binary receives on the application thread.

| Default 256-byte ping | Before | After |
| --- | --- | --- |
| Best-effort p50 median | 421.1 us | 7.7 us |
| Best-effort p99 median | 6310.0 us | 11.3 us |
| Reliable p50 median | 621.4 us | 8.4 us |
| Reliable p99 median | 6531.2 us | 22.6 us |

All five rounds in each cell are retained; the fastest best-effort before
p99 (6097.7 us) and the slowest after (13.8 us) remain in the report.

| Default 20000-sample throughput | Before | After |
| --- | --- | --- |
| Best-effort unbatched median | 385.7k/s, losses 0–2881 | 466.3k/s, 0 lost |
| Best-effort batch-32 median | 1475.0k/s, losses 0–3840 | 2622.3k/s, 0 lost |
| Reliable unbatched median | 331.9k/s, 0 lost | 310.8k/s, 0 lost |
| Reliable batch-32 median | 414.7k/s, 0 lost | 324.4k/s, 0 lost |

Reliable throughput did not improve in this comparison: unbatched is 6%
lower and batched is 22% lower by median, with after/batched ranging 13.4–132.7
ms. The earlier run of the same comparison (default-receive-compare.json,
before the backlog rule) measured 1.56M/s for after/batched, so this workload
is bimodal and must not be summarized as a gain. Those slower observations
are retained. Best-effort batch loss also still occurs under a fast sender:
default-receive-three-engine-final.json records one 64-sample loss in three
runs.

default-receive-share-burst.json monitors the owned reader socket over eight
alternating best-effort batch bursts on the final binary. The frozen default
loses 3744, 3840, 0, 3840, 0, 288, 3840 and 3840 samples (median 3840); the
final default loses 0, 0, 160, 608, 0, 2816, 32 and 0 (median 0). The median
improves but four of eight final runs still drop packets, so burst loss is
not solved. Every drop is kernel socket overflow: the sender bursts at roughly
8M samples/s while the receiver sustains about 2.6M/s, so the 8 MiB effective
socket buffer only just absorbs the difference. Reader rejection counts stay
zero. This is a receive throughput limit to address next, not a queue-limit
defect.

default-receive-three-engine-final.json keeps all 54 attempts: 52 pass and
two FastDDS-to-FastDDS reliable batched cases fail their own acknowledgment
and delivery gates after about six seconds. ddsz passes all eighteen of its
cases.

| Final 256-byte workload | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Best-effort ping p50 / p99 | 7.6–8.0 / 11.8–13.9 us | 24.6–25.0 / 26.3–420.3 us | 16.7–17.1 / 36.7–44.3 us |
| Reliable ping p50 / p99 | 8.3–8.5 / 19.7–22.3 us | 36.3–36.5 / 41.8–48.5 us | 16.3–16.5 / 57.6–1863.0 us |
| Best-effort unbatched median | 461.0k/s, 0 lost | 148.1k/s, 4234–5038 lost | 274.1k/s, 0 lost |
| Best-effort batch-32 median | 698.5k/s, 0–64 lost | 162.5k/s, 3105–3384 lost | 552.5k/s, 0 lost |
| Reliable unbatched median | 289.4k/s, 0 lost | 126.7k/s, 0 lost | 132.8k/s, 0 lost |
| Reliable batch-32 median | 312.5k/s, 0 lost | 143.7k/s, 1 of 3 pass | 281.0k/s, 0 lost |

This is one host, one payload and the stated CPU topology. ddsz leads every
measured category here, but the occasional best-effort loss, the bimodal
reliable batched throughput, the 2 MiB per-participant receive buffers and the
unmeasured protocol/workload breadth mean the overall "strongest DDS" claim is
still not established. All failed attempts, slow observations and socket-drop
snapshots are preserved.

Reproduce:

    zig build test-all -j1 --summary all
    zig build test-loss -Doptimize=ReleaseFast --summary all
    python3 -B bench/protocol/evidence/default-mode-handoff.py --repeats 5 --output /tmp/handoff.json
    python3 -B bench/protocol/evidence/default-receive-compare.py /tmp/default-compare.json 5
    python3 -B bench/protocol/evidence/burst-socket-monitor.py --before /nav_env/project-z/ddsz-reactor-spin-before --repeats 8 --output /tmp/burst.json
    python3 -B bench/protocol/benchmark.py --skip-build --repeats 3 --count 20000 --latency-count 500 --payloads 256 --output /tmp/three-engine.json
