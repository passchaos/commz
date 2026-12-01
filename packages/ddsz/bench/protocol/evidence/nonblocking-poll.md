# Application-thread receive ownership and nonblocking takes

The starting checkpoint is c5e0266. The preceding datagram-feedback.md
retains the ordinary reliable tail observations and best-effort loss that
motivated this work. Shared memory and data sharing remain disabled.

## Confirmed loss source

best-effort-socket-before.json retains twelve unchanged 20000-sample,
256-byte native runs, with three repeats of each reliability/batching
combination. The owned reader UDP inode is checked against its process.
Nonbatched best-effort losses are 5533, 1005 and 781 samples, with socket
drop counters 5534, 1005 and 781. Two batched cases lose 3840 samples with
121 socket drops; one is an end marker and 120 DATA packets each hold 32
samples. The third batched attempt has no loss. All reliable attempts
deliver completely; one has 193 UDP drops and takes 91.69 ms to recover.

This distinguishes kernel drops from a reader queue capacity issue. The
reader uses the benchmark's configured 32768 sample/per-instance limits;
3840 missing samples is 120 datagrams, not an integer queue limit. Both
application and event threads are pinned to receiver CPU 13. The benchmark's
busy `takeInto` loop only observes cached samples, so receiving depends on
the competing event thread getting CPU time before the effective 8 MiB
socket buffer overflows. The requested receive buffer remains 4 MiB.

nonblocking-poll-probe.patch changes only the adapter in the separate
/nav_env/project-z/ddsz-nonblocking-poll-probe checkout: enable the existing
application receive option and call pollUserData on empty takes. Library
sources remain at c5e0266. nonblocking-poll-probe-comparison.json retains
twenty-four alternating runs. All six probe best-effort attempts deliver
every sample with zero observed UDP drops, while the original path still
loses samples. Probe reliable attempts also deliver fully with zero socket
drops, but delivery timing remains variable, so this probe alone does not
establish a general reliable throughput improvement.

## Implementation and regressions

reader/application_poll.zig owns the receive buffers, an atomic exclusive
claim, the idle lease, callback deferral and diagnostics. The option reserves
2 MiB for at most 32 datagrams per address family. Saturated receives grow
through 1/2/4/8/16/32 packets; a short or idle receive resets the next call
to one. Only one application caller can use these buffers at a time; a
contending caller returns without blocking or consuming a packet. The
reactor yields user-unicast sockets while reception is in progress and for
the existing one-millisecond idle lease, then resumes them. Discovery,
timers, multicast and deferred callbacks stay on the event path.

With Config.app_thread_data_poll enabled, nonblocking take and takeInto
receive a bounded batch before acquiring the participant mutex when the
queue is empty. Cached samples retain their existing fast path. An
undersized takeInto buffer leaves the newly received sample queued. The
option still allocates no application receive buffers with DDS-Security
configured. The new state replaces the participant's separate buffer,
counter and ownership fields; the owning modules keep the logic together.

nonblocking-poll-before.log retains six failing unit regressions and one
failing integration regression against the old receive code. The concurrent
case holds the participant mutex after the first packet is read, then runs
a second application receiver: the first packet's sixteen 0x01 payload
bytes become sixteen 0x02 bytes from the second packet. This is a direct
shared-buffer corruption reproduction. Nonblocking takes also fail to
receive with the event loop stopped, and batches remain at one packet.

nonblocking-poll-after-debug.log passes all fifteen focused checks: direct
take/takeInto ingress, short-buffer retention, disabled-mode fallback,
concurrent buffer preservation, bounded adaptive batches and idle reset,
IPv6 ingress and real discovery/callback integration. The callback cases
stop the reactor before reception to force application ingress, confirm no
inline callback occurs, then restart it and check the callback thread ID
differs from the caller. Existing application-poll integration cases are
now in tests/reader/application_poll.zig with atomic callback observations
and process-specific topics. The first two fixture compilation failures
remain in separately named logs; their socket cast/mutability corrections
do not alter any runtime assertion.

## Final verification and measurement setup

The adapter accepts DDSZ_BENCH_APP_POLL=1 and records the requested mode,
actual application-polled datagrams, reader queue peak and rejected samples.
The identical adapter is built against the frozen c5e0266 library in
/nav_env/project-z/ddsz-nonblocking-poll-before. Its original adapter binary
is preserved as zig-out/bin/ddsz-protocol-bench-original. Both variants use
the same 4 MiB socket buffer, 32768 KEEP_ALL limits, 32768 maximum datagram,
31000 fragment size, CPUs 12/13 and original payload/accounting/ACK gates.
The new adapter contains no explicit pollUserData call: measured application
ingress must come through the production take API.

Final optimized/full checks and all measured modes are recorded below once
the frozen builds complete. Earlier failures and slow observations remain
unchanged in their original reports.

## Retained control timing regression

The first final source passed 94 optimized and 702 Debug checks (one skipped)
and all 72 native mode/version accounting gates. Enabled after-mode completed
all twelve throughput attempts with no socket drops or rejected samples.
The requested before-mode had zero application-polled datagrams, while the
after-mode recorded actual ingress through the take API. All six mixed SDK
loss attempts and four no-loss checks also completed, and all eighteen
reliable interop pairings passed.

However, nonblocking-poll-sdk-loss.json retained Cyclone delivery at roughly
1552–1556 ms instead of the preceding roughly 157–162 ms observations;
nonblocking-poll-sdk-no-loss.json retained 501/529 ms Cyclone deliveries.
These correct but slow attempts are not replaced by the follow-up checks.
The first three-engine result also retains all 54 attempts, including three
FastDDS self-pair reliable batched failures.

nonblocking-poll-control-before.log directly reproduces an armed positive
ACK deadline without any reactor wake request. Application reception can
change the next deadline after the reactor has computed its sleep and yielded
the user sockets. Activation notification before reception does not notify
that later change. The first construction of this regression also exposed
the ACK interval conversion overflow; its original failure remains in
nonblocking-poll-control-config-overflow.log. That independent overflow fix
is recorded in ack-interval.md and committed as d1d23be.

Application receive state now coalesces wake requests for newly armed or
earlier deadlines until the receive pass finishes. Positive ACK scheduling,
whole-sample and fragment feedback retries, and outgoing repair publication
notify that state. Equal/later deadlines and cancellation do not request
additional wakes. This refreshes the reactor's timeout after control state
has changed while avoiding a wake for every empty application poll.

## Verified final source

nonblocking-poll-control-release.log passes all 95 optimized checks and
builds the final ReleaseFast adapter. nonblocking-poll-control-full-debug.log
passes 494 unit tests, one skipped, and 211 integration tests. The formerly
failing control-wake regression now observes the wake descriptor immediately
after a new ACK deadline is armed. The separate ACK conversion tests also
pass after their commit/pull/verification/push sequence.

nonblocking-poll-final-native-comparison.json retains all 72 attempts from
three alternating rounds of both variants, both application receive modes,
both reliability modes, throughput with/without batching and ping-pong.
Every original accounting and payload gate passes. All twelve after/app-mode
throughput attempts deliver 20000 samples with zero UDP socket drops and
zero rejected samples. Before/app-mode records zero application-polled
datagrams: the same adapter requests the feature, but its original nonblocking
take path does not receive. After/app-mode records actual ingress through
the production take API, with no explicit adapter poll call.

| Application mode, 256-byte throughput | Before median / missing samples | After median / missing samples |
| --- | --- | --- |
| Best-effort unbatched | 366.4k/s / 534, 0, 7766 | 450.8k/s / 0, 0, 0 |
| Best-effort batch 32 | 1401.9k/s / 1600, 3840, 3840 | 2820.1k/s / 0, 0, 0 |
| Reliable unbatched | 317.6k/s / 0, 0, 0 | 286.0k/s / 0, 0, 0 |
| Reliable batch 32 | 1324.8k/s / 0, 0, 0 | 1237.8k/s / 0, 0, 0 |

Rates count received samples. The incomplete best-effort baseline must not
be interpreted as equivalent full delivery. Reliable medians are lower in
this sequence, despite narrower after ranges: unbatched after is
68.649–76.605 ms versus before 59.573–147.541 ms, and batch after is
15.249–16.162 ms versus before 14.367–49.065 ms. No broad reliable throughput
gain is claimed. Default/background-mode losses and slow observations remain
in the same report, including an after/unbatched reliable 103.515 ms run.

Reliable application-mode ping p50 changes from 621.766–622.127 us to
8.343–8.686 us. The after p99 observations are 223.206/27.556/217.614 us,
and remain visible alongside the before 6092.467–7364.248 us results. The
remaining roughly 200 us tail is unresolved; the event-loop spin budget
is also 200 us, but timing similarity alone does not establish its cause.

nonblocking-poll-control-cyclone-loss.json first repeats the timing regression
three times after the wake fix: all pass at 143.878–160.207 ms, replacing the
wait for a roughly 1.55 s control cadence. The corresponding no-loss probe
passes at 54.580–56.216 ms with zero NACK_FRAG feedback, versus the earlier
roughly 500 ms waits. The older correct-but-slow runs stay untouched.

nonblocking-poll-final-sdk-loss.json repeats all six mixed-loss attempts
after final source verification. All deliver 64 samples and the end marker,
verify the requested three fragment drops per sample, complete initial
sequence-one loss and two dropped whole-sample requests, and pass both ACK
barriers. FastDDS delivery is 89.960–128.830 ms; Cyclone is
143.874–147.708 ms. nonblocking-poll-final-sdk-no-loss.json passes all four
checks with zero NACK_FRAG feedback. It retains FastDDS 11.318/104.918 ms and
Cyclone 58.314/55.252 ms observations, including the slow FastDDS run.
nonblocking-poll-final-validation.json passes all eighteen reliable engine
pairings in both throughput and ping-pong directions.

nonblocking-poll-final-three-engine.json retains 54 attempts, 51 successes
and three FastDDS-to-FastDDS reliable batched ACK/delivery failures. All
eighteen ddsz cases pass, and its twelve throughput runs have complete
delivery, including best-effort. The adapters and transport settings are
unchanged apart from the explicit ddsz application receive option.

| Final 256-byte workload | ddsz median | FastDDS median | Cyclone median |
| --- | --- | --- | --- |
| Best-effort unbatched | 449.2k/s, 0 lost | 146.0k/s, 4702–4889 lost | 278.8k/s, 0 lost |
| Best-effort batch 32 | 2632.8k/s, 0 lost | 161.7k/s, 1710–3446 lost | 543.3k/s, 0 lost |
| Reliable unbatched | 296.8k/s, 3/3 pass | 127.4k/s, 3/3 pass | 138.6k/s, 3/3 pass |
| Reliable batch 32 | 1405.6k/s, 3/3 pass | none, 0/3 pass | 264.9k/s, 3/3 pass |
| Reliable ping p50 | 8.389 us, 3/3 pass | 36.157 us, 3/3 pass | 16.444 us, 3/3 pass |

This is a single host and payload with the stated CPU/thread topology.
The ddsz reliable batch 52.058 ms observation and all reliable ping p99
216.447–219.457 us observations remain in the report. These tails, default
receive-mode losses and unmeasured protocol/workload breadth prevent an
overall industry-lead claim. The comparison uses FastDDS 3.6.2 at
39303846fb8534ef69fa65f9fa4bcc9e6a7c995a and CycloneDDS 0.10.5 at
2cdd114cbd18340c606573b4cc8dc20cc161ec5a. Cyclone's local configuration
parser maps MB to 1048576 bytes, confirming the requested socket budget
matches the other adapters' 4 MiB.

nonblocking-poll-final-source-check.json verifies final source and binary
fingerprints, identical adapters, the unchanged frozen library, actual
application ingress, all complete-delivery claims and retained reference
failures. It records optimized/full test hashes and integration source
hashes. nonblocking-poll-final-sdk-checks.json retains every command and
exit code, including the nonzero three-engine result.

Reproduce the relevant checks:

    zig build test-application-polling test-datagram-feedback test-receive-feedback test-recovery protocol-bench -Doptimize=ReleaseFast --summary all
    zig build test-all -j1 --summary all
    zig test src/dds/reader/ack_interval.zig
    DDSZ_BENCH_APP_POLL=1 python3 -B bench/protocol/fragment_relay.py --wait-ready --count 64 --drops 3 --drop-initial-sample --drop-whole-requests 2 --repeats 3 --domain 50 --output /tmp/nonblocking-loss.json
    DDSZ_BENCH_APP_POLL=1 python3 -B bench/protocol/benchmark.py --skip-build --validate-only --output /tmp/nonblocking-interop.json
    DDSZ_BENCH_APP_POLL=1 python3 -B bench/protocol/benchmark.py --skip-build --repeats 3 --count 20000 --latency-count 500 --payloads 256 --output /tmp/nonblocking-three-engine.json
