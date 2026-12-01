# Cooperative event spinning and application receive leases

The starting checkpoint is a669666. nonblocking-poll.md retains reliable
application-mode ping p99 around 216–219 us after nonblocking receive and
control deadline wakeups were implemented. This work keeps the DDS protocol
scope, UDP transport, payload checks and shared-memory exclusion unchanged.

## Isolated causal probe

The background event loop uses runThread's idle spin, not stepSpin. Even
while application reception owns the user-unicast sockets, drainAll removes
those sockets from its poll set and the thread can continue spinning until
the 200 us idle budget expires. Both event and application threads share
receiver CPU 13 in the benchmark.

/nav_env/project-z/ddsz-reactor-spin-before freezes a669666 and its existing
ReleaseFast binary. /nav_env/project-z/ddsz-reactor-spin-probe changes only
five lines in runThread: call a full step while application reception is
active. reactor-spin-probe.patch preserves the exact probe change. The
original early build attempted before checkout completion and failed to find
build.zig; reactor-spin-probe-setup-failure.log is retained. The completed
checkout then built successfully in reactor-spin-probe-build.log.

reactor-spin-probe-ping.json retains forty alternating runs: ten rounds of
500 pings plus 500 warmups, both reliability modes and both variants. All
complete reply and payload gates pass. Reliable before p99 spans
216.519–460.555 us; probe p99 spans 20.601–34.676 us. Before reliable p50 is
7.880–8.481 us and probe is 7.954–8.371 us. Best-effort p99 ranges
8.204–9.009 us before and 8.130–24.167 us in the probe. The slow probe
best-effort observations remain visible. No throughput or overall-lead
claim follows from this isolated scheduling probe.

## Lease resumption and implementation

Skipping the competing idle spin must preserve user-socket resumption.
Previously, application polling's one-millisecond idle lease did not bound
ppoll's wait. The reactor could build a poll set without user sockets and
sleep for its longer normal timeout after the application stopped polling.
reactor-spin-lease-before.log reproduces this with an already queued UDP
sample, no application receive call and no setup wake traffic. Its bounded
resumption check fails while all other application ingress checks pass.

reader/application_poll.State.remainingLeaseNs now reports the next lease
transition. An idle active lease returns its remaining duration; reception
still in progress returns a one-millisecond recheck after its initial lease
expires. Inactive/disabled states add no deadline. Participant.step takes
the earliest application lease transition as well as its existing timer
deadlines, then rebuilds its poll set when the lease ends.

dds/reactor_loop.zig owns the event loop's polling policy. Application
ownership immediately selects a full control/discovery step without a
competing idle spin. Without application ownership, the original traffic
drain and idle spin continue; disabled application mode adds no ownership
checks to that path. Spin budget conversion widens before multiplying,
including the distinct event-loop and reader-wait caps. The participant's
large implementation now delegates this cohesive scheduling logic.

reactor-spin-after-debug.log passes eighteen ingress, callback and lease
checks. reactor-spin-loop-unit.log passes the three standalone policy and
spin-conversion checks. The scheduler module is explicitly imported into
the root test block so full and focused roots also execute those tests.
The initial lease-test constant scope compile failure remains separately
in reactor-spin-after-lease-scope-failure.log. All fixture payload, callback,
resumption and timeout assertions remain unchanged.

## Final verification

Final optimized/full gates and repeated benchmark/SDK outcomes are recorded
below after completion. The source remains fixed while those builds run.

## Retained final feedback ordering failure

The first complete scheduler source passed 100 optimized tests and all
499 unit plus 211 integration tests (one skipped). reactor-spin-final-ping.json
retains all eighty initial final-source ping attempts, and
reactor-spin-throughput.json retains all forty-eight throughput attempts.
All original packet/payload/accounting gates pass. Initial application-mode
reliable ping p99 is 19.648–33.777 us versus before 31.602–251.177 us.

The initial throughput comparison also records higher after/application
unbatched reliable delivery times. reactor-spin-throughput-triage.json
rotates the before, spin-only probe and full after binaries for fifteen
attempts. reactor-spin-cross-throughput.json crosses before/after sender
and receiver binaries for twenty more attempts. All deliver fully; most
duration is already spent in the write phase. The crossover does not repeat
the earlier throughput difference consistently. All original slow results
remain preserved, and no general throughput gain is claimed.

reactor-spin-sdk-loss.json retains six initial mixed-loss attempts, five
passing and one failing the original NACK_FRAG serial-order gate. The failed
FastDDS run delivers all 64 samples and the end marker, but feedback counts
include 175 before 174 and other inversions. Timed reactor feedback and
application feedback allocate candidate counts under the participant mutex,
then race for the control send lock. Preparation order therefore need not
match actual UDP emission order. This failed gate is retained even though
delivery succeeded. The first peer comparison also retains its FastDDS
self-pair reliable batched ACK failure in reactor-spin-three-engine.json.

reader/feedback_serial_tests.zig directly reverses prepared NACK_FRAG counts.
reactor-spin-feedback-serial-before.log fails all three new plain/wrap/protected
regressions: an already overtaken candidate is sent with the old serial.
The emitter now commits the serial under the existing control send lock,
using the full 32-bit modular order. An overtaken or repeated candidate gets
a fresh count; a still-new candidate retains its count. The writer proxy's
last emitted count is preserved on SEDP refresh and verified in the existing
refresh regression. Protection and addressed sample/reader remain unchanged.
reactor-spin-feedback-serial-after.log passes all 39 feedback checks.

The server restart interrupted the turn after that test process finished.
Recovery checked its authoritative log and confirmed 39/39 success and no
remaining process; the build was not restarted merely because the session
handle was no longer available.

reactor-spin-serial-release.log passes all 103 optimized checks and builds the
final adapter. reactor-spin-serial-full-debug.log passes all 502 unit and
211 integration tests, with one skipped. reactor-spin-serial-sdk-loss.json
then repeats five rounds of both SDKs: all ten mixed-loss attempts pass
full delivery, requested loss exercise, data/end ACKs and strict NACK_FRAG
serial advancement. FastDDS delivery is 93.029–124.914 ms; Cyclone is
105.498–110.672 ms. The original serial failure stays untouched.

## Final binary measurements and limits

reactor-final-ping.json repeats all eighty version/mode/reliability attempts
on the final serial-fixed binary. Every ping/pong count, sequence and payload
gate passes. The same 256-byte adapter, 500 measured pings and 500 warmups,
CPUs 12/13, 200 us configured spin and original timeout are used.

| Reliable ping, application mode | Before | Final after |
| --- | --- | --- |
| Median of p50 observations | 8.338 us | 8.347 us |
| Median of p99 observations | 217.626 us | 19.931 us |
| Full p99 observation range | 19.573–428.270 us | 18.870–36.416 us |

The p99 median changes by about 10.9 times in these ten alternating rounds.
The low before observation and largest after observation both remain in the
report. Default/background reliable ping retains p99 medians 6725.653 us
before and 7043.460 us after, with large scheduling tails in both variants.
Application-mode best-effort p99 median increases from 8.310 us to 13.472 us;
the slower 16.823 us after observation is retained. This change improves the
measured reliable tail and does not claim all latency workloads improve.

reactor-final-throughput.json retains all forty-eight alternating attempts,
including both receive modes and reliability/batching combinations. All
original accounting gates pass and reliable delivery is complete. Enabled
after/unbatched reliable delivery is 71.811–77.438 ms versus before
68.016–77.060 ms; its median delivered rate is 259.2k/s versus 271.5k/s.
Enabled reliable batch delivery is 12.977–46.979 ms after versus
14.481–15.990 ms before, with median rates 1322.4k/s and 1374.8k/s.
These throughput regressions and slow observations are retained; there is
no general throughput improvement claim.

One enabled after/best-effort batch attempt loses 1600 of 20000 samples
with 51 UDP socket drops: fifty 32-DATA packets plus one repeated end marker.
The application mode does not prevent every kernel-capacity burst loss.
Default/background-mode losses remain, including 3840-sample batched losses
in both variants. Reader rejection counts are zero. Kernel drop snapshots,
full actor logs and all timing observations remain in the report.

reactor-final-sdk-no-loss.json passes all six 64-sample checks with zero
NACK_FRAG feedback. It retains FastDDS 7.326–105.887 ms and Cyclone
43.680–44.807 ms delivery, including the slow FastDDS observation.
reactor-final-validation.json passes all eighteen reliable pairings,
including SDK-to-ddsz and ddsz-to-SDK throughput and ping-pong.

reactor-final-three-engine.json retains all 54 attempts, 50 successes and
four failed reference-engine gates: two FastDDS self-pair reliable batched
ACK timeouts and two Cyclone self-pair best-effort ping/pong timeouts. All
eighteen ddsz accounting checks pass, but one best-effort batch loses 960
samples. Best-effort accounting explicitly permits recorded loss, so this
case cannot support a full-delivery claim.

| Final 256-byte workload | ddsz | FastDDS | Cyclone |
| --- | --- | --- | --- |
| Reliable unbatched median | 276.4k/s, 3/3 pass | 127.6k/s, 3/3 pass | 130.9k/s, 3/3 pass |
| Reliable batch median | 1367.3k/s, 3/3 pass | 146.8k/s, 1/3 pass | 305.1k/s, 3/3 pass |
| Reliable ping p50 median | 8.426 us, 3/3 pass | 36.370 us, 3/3 pass | 16.463 us, 3/3 pass |
| Reliable ping p99 range | 20.880–27.824 us | 42.806–156.816 us | 41.509–2219.094 us |

Rates above summarize successful runs only; failed attempts remain available.
The single host, one payload and specified thread/CPU topology do not prove
overall DDS performance or functionality leadership. Default-mode scheduling
tails, best-effort kernel drops and broader protocol/workload verification
remain open. Shared memory and data sharing are disabled for both references.
FastDDS 3.6.2 source is 39303846fb8534ef69fa65f9fa4bcc9e6a7c995a; CycloneDDS
0.10.5 source is 2cdd114cbd18340c606573b4cc8dc20cc161ec5a.

reactor-final-source-check.json verifies the final benchmark binary, source
hashes, unchanged frozen before source, identical adapters, all native and
SDK counts, actual application ingress, strict serial advancement and the
retained losses/failures. It records final test hashes. The SDK driver
reports its nonzero reference-engine comparison status rather than dropping
those attempts. Every failed experiment and slow result remains under its
original name.

Reproduce the relevant checks:

    zig build test-reactor-scheduling test-datagram-feedback test-receive-feedback test-recovery protocol-bench -Doptimize=ReleaseFast --summary all
    zig build test-all -j1 --summary all
    DDSZ_BENCH_APP_POLL=1 python3 -B bench/protocol/fragment_relay.py --wait-ready --count 64 --drops 3 --drop-initial-sample --drop-whole-requests 2 --repeats 5 --domain 50 --output /tmp/reactor-loss.json
    DDSZ_BENCH_APP_POLL=1 python3 -B bench/protocol/benchmark.py --skip-build --validate-only --output /tmp/reactor-interop.json
    DDSZ_BENCH_APP_POLL=1 python3 -B bench/protocol/benchmark.py --skip-build --repeats 3 --count 20000 --latency-count 500 --payloads 256 --output /tmp/reactor-three-engine.json
