# RTPS message feedback coalescing

Reliable receive feedback now observes all user submessages in a received
RTPS message before constructing the final ACKNACK bitmap. The frozen baseline
is a1f40d1 in /nav_env/project-z/ddsz-datagram-feedback-before; its existing
ReleaseFast benchmark binary was copied unchanged before production edits.
All experiments use UDPv4 without shared memory or data sharing.

## Confirmed packet behavior

The original batched delivery concern was a retained 820.04 ms delivery with
7.86 ms of writes in sample-feedback-ordinary-comparison.json. The writer's
same-base repair suppression is 2 ms. Feedback emitted after each DATA advances
the ACK base and therefore bypasses that suppression while requesting later
DATA submessages that have not yet been parsed from the same message.

datagram-feedback-before.log retains two failing real UDP packet regressions:
32 DATA generated 31 ACKNACKs and 16 DATA generated 16 ACKNACKs. After message
coalescing, both cases generate one ACKNACK. The complete case acknowledges
through sequence 32; the incomplete case still requests sequences 17–32.
Directed HEARTBEAT_FRAG feedback retains the second addressed reader.

reader/datagram_feedback.zig owns the classifier, owner-scoped thread-local
collector and fresh-window emission. A bounded sixteen-entry array groups
writer/reader pairs; overflow sends through the existing immediate path.
Single ordinary DATA retains its latency and piggyback path. Encrypted messages
are conservatively scoped; recursive decrypted dispatch for the same
participant shares the outer collector. Other participants and threads retain
their own receive scopes. The emitter revalidates the reliable matched reader,
writer endpoint, current receive window, locator and reader protection material.
Whole-sample requests still pass through the existing fragment-selection and
bounded feedback retry implementation.

The protected regressions first failed with UnprotectedFeedback in
datagram-feedback-protection-before.log, for both 32 DATA and a decrypted
whole RTPS message retaining genuine later gaps. The collector now preserves
required protection across later requests and selects current reader key
material at emission. A later non-null key replaces an earlier key, and a
request without a key cannot clear the prior protection requirement.

## Initial ordinary comparisons

datagram-feedback-native-comparison.json retains five alternating rounds,
twenty attempts, with 20000 samples of 256 bytes, reliable KEEP_ALL and batch
32. Every attempt passed full payload, uniqueness, delivery and both ACK gates.
These measurements precede the final protected-feedback refinement; their
source and binary fingerprints remain preserved.

| Workload | Before median delivery / range | Initial after median delivery / range |
| --- | --- | --- |
| Unbatched | 64.091 ms / 56.503–74.169 ms | 63.470 ms / 59.791–154.875 ms |
| Batched | 46.054 ms / 13.488–792.463 ms | 47.827 ms / 13.178–48.116 ms |

The batched slow observations improve in this experiment, while the median
delivered rate remains similar: 434.3k/s before and 418.2k/s initially after.
The after/unbatched 154.875 ms observation is retained. These results do not
establish a broad throughput improvement or industry performance leadership.

burst-socket-before.json separately retains ten original monitored bursts.
One took 196.66 ms, with 1055 reader UDP socket drops and a maximum sampled
rx_queue of 7,881,248 bytes. The benchmark requests a 4 MiB receive buffer;
Linux doubles it. The socket was close to that effective 8 MiB limit.

datagram-feedback-socket-comparison.json repeats ten alternating monitored
rounds, with the same strict workload. All twenty attempts passed; both
variants had zero observed socket drops. Sampled queue maxima were 5,412,800
bytes before and 5,679,040 after. Before delivery ranged 15.56–47.41 ms and
initial after delivery ranged 12.53–49.43 ms. Both monitored variants lacked
the earlier large slow point, so this run alone cannot attribute a reduction
in socket drops to the fix. burst-socket-monitor.py verifies the port's inode
belongs to the owned receiver process and retains its 10 ms observations.

## Independent relay capacity correction

datagram-feedback-sdk-loss.json retains all six initial mixed-loss attempts,
including one FastDDS failure. That attempt failed before the routing-ready
signal: the independent relay's pending queue exceeded its 4 MiB limit, with
zero forwarded packet events. Sixty-four 65536-byte samples alone use 4 MiB;
the end marker and RTPS headers make the complete initial burst larger.

datagram-feedback-relay-capacity-before.log reproduces this limit using the
full 64-sample burst and end marker ahead of the ready signal. The relay queue
now remains bounded at 8 MiB and 4096 datagrams. It records peak occupancy and
retains hashes, timestamps and sizes of unforwarded and rejected packets when
the bound is exceeded. The new regressions check full ordered release after
readiness and explicit bounded overflow; the existing real UDP tests continue
to verify byte preservation, loss selection, readiness and feedback counts.
datagram-feedback-relay-capacity-after.log passes all eight checks.

datagram-feedback-sdk-loss-capacity-fixed.json retains all six repeated
mixed-loss checks after this harness correction. Each delivers 64 samples
plus the end marker, targets fragment two three times per sample, fully drops
the initial sequence-one sample and drops the first two whole-sample requests.
Every requested drop, routing-ready marker, complete delivery, uniqueness and
data/end ACK barrier is verified. All six pass. One pending queue peak is
4,223,744 bytes, above the old limit. FastDDS delivery is 97.82–100.39 ms;
CycloneDDS delivery is 154.05–161.41 ms. No payload, loss policy, timeout or
accounting gate was relaxed.

datagram-feedback-sdk-no-loss.json also retains four 64-sample checks, all
passing with zero NACK_FRAG feedback. These initial SDK measurements precede
the final protected-feedback refinement.

## Retained implementation verification

datagram-feedback-release.log passes 76 optimized checks and builds the
ReleaseFast adapter. datagram-feedback-full-debug.log passes 481 unit tests,
one skipped, and 210 integration tests before the protected regression was
added. Earlier compilation failures and intermediate successful runs are
retained under their original datagram-feedback names, including the EntityId
parser correction. Final protected-source verification and measurements are
recorded below when complete.

## Final protected source and retained follow-up failures

datagram-feedback-protection-release.log passes all 79 optimized checks.
datagram-feedback-protection-full-debug.log passes all 484 unit tests, one
skipped, and 210 integration tests. This verifies the final production source.

datagram-feedback-final-checks.json records the next complete measurement
sequence, including its commands and exit codes. Native, monitored bursts,
SDK mixed loss, SDK no-loss and eighteen ordinary interoperability pairings
all pass. The three-engine comparison retains 54 attempts, including two
FastDDS-to-FastDDS reliable batched acknowledgment failures and one ddsz
reliable ping ReplyTimeout. The latter Pong had received all 1000 requests.
These results are retained rather than replaced by later successful probes.

The final native comparison includes after/unbatched delivery observations
of 95.37–138.99 ms with one or two late samples, while before/unbatched ranges
57.02–66.43 ms. datagram-feedback-unbatched-socket.json repeats five alternating
rounds on domain 80. All ten complete with zero observed socket drops; before
delivery ranges 57.34–73.29 ms and after 58.95–67.18 ms. This probe does not
establish the cause of the preceding slow observations or eliminate their
significance. The final monitored batched comparison also retains a 65.16 ms
after observation; no sampled socket drops occur in either variant.

datagram-feedback-ping-comparison.json repeats ten alternating reliable
500-ping runs. Before passes all ten; after passes seven and retains three
ReplyTimeout failures, each after Pong received all 1000 requests. The adapters
had immediately destroyed Pong after writing the last reply, before the
driver confirmed Ping had received it. This made the closing interval part of
the last-reply delivery test.

datagram-feedback-lifetime-before.log deterministically reproduces premature
Pong release with controlled actor processes. benchmark.py now holds Pong's
stdin open while the sender runs. All three adapters retain their endpoints
after reporting their full request count; the driver sends EOF after the
sender finishes its original complete-reply and payload checks. Existing
bounded failure cleanup remains active. datagram-feedback-lifetime-after.log
passes the successful final-reply and sender-failure release/log checks. The
hold occurs after Pong's measured work and does not alter RTT accounting,
sample counts, payload checks, ACK gates or timeouts.

/nav_env/project-z/ddsz-datagram-feedback-held-before keeps production source
at a1f40d1 and copies the same updated benchmark adapters from the working
checkout. Its separate build permits a fair before/after comparison with the
same closing behavior; the original frozen baseline and all preceding results
remain unchanged.

## Matching-adapter final measurements

datagram-feedback-held-ping-comparison.json retains twenty alternating
500-ping runs with identical updated adapters. All ten before and ten after
attempts pass complete reply delivery. The old failing runs remain in their
original reports. Holding Pong until sender completion removes the observed
closing failures without changing the measured packet exchange or its gates.

datagram-feedback-held-native-comparison.json retains all twenty alternating
20000-sample/256-byte reliable runs with the matching adapters. All pass full
payload, uniqueness, delivery and both ACK barriers.

| Workload | Before median delivery / range | Final after median delivery / range |
| --- | --- | --- |
| Unbatched | 61.440 ms / 56.201–92.288 ms | 72.570 ms / 59.139–150.460 ms |
| Batched | 46.856 ms / 14.457–855.637 ms | 24.669 ms / 18.963–36.198 ms |

Batched median delivered rate changes from 426.8k/s to 810.7k/s, about 1.90
times in these five rounds. Unbatched median changes from 325.5k/s to 275.6k/s
and still has large slow observations. Both outcomes are retained; the
batched improvement does not establish a general throughput improvement.

datagram-feedback-held-socket-comparison.json retains twenty alternating
monitored reliable bursts. All deliver completely and pass both ACK barriers.
Before delivery ranges 32.594–96.470 ms, with a maximum observed socket drop
counter of 223. After ranges 13.085–48.786 ms, with zero observed socket drops
in all ten attempts. Median delivered rates are similar in this monitored
sequence: 427.1k/s before and 433.0k/s after. The separate unmonitored comparison
and every preceding monitored sequence remain available.

datagram-feedback-held-sdk-loss.json passes all six 64-sample mixed-loss
attempts with the original fragment, initial-sample, whole-request and end
marker loss selectors. FastDDS 3.6.2 delivers at 95.588–103.112 ms; CycloneDDS
0.10.5 at 156.977–162.365 ms. datagram-feedback-held-sdk-no-loss.json passes
all four 64-sample checks with zero NACK_FRAG responses. The eighteen reliable
throughput/ping-pong pairings in datagram-feedback-held-validation.json all
pass, including both directions between each SDK and ddsz.

datagram-feedback-held-three-engine.json retains all 54 ordinary attempts:
50 succeed, three FastDDS-to-FastDDS reliable batched cases fail their
acknowledgment/delivery gates, and one Cyclone-to-Cyclone best-effort ping
fails its reply/pong timeout gates. All eighteen ddsz cases pass their original
accounting gates. Reliable throughput delivers all samples; best-effort ddsz
runs still lose 885–3870 of 20000 samples (4.4–19.4%). Best-effort throughput
accounting explicitly permits recorded loss, so these cases must not be
interpreted as complete delivery. No failing attempt is discarded.

| Reliable 256-byte workload | ddsz successful median | FastDDS successful median | Cyclone successful median |
| --- | --- | --- | --- |
| Unbatched, 3 attempts each | 291.7k/s, 3/3 pass | 125.4k/s, 3/3 pass | 131.6k/s, 3/3 pass |
| Batched, 3 attempts each | 403.9k/s, 3/3 pass | none, 0/3 pass | 270.3k/s, 3/3 pass |

This is one host, one payload size and the specified UDP adapter topology.
Together with the retained unbatched slow points and best-effort losses, it
does not establish overall DDS functionality or performance leadership.

datagram-feedback-held-source-check.json verifies that the final production
sources still match the source snapshot used for the 79 optimized and complete
Debug tests. Frozen production sources remain at a1f40d1; benchmark adapter
and harness fingerprints match between before and after. The only source
differences are build.zig, participant.zig and the two new reader modules.
Final benchmark binaries, source hashes, test-log hashes, case counts and
all retained peer failures are recorded. datagram-feedback-held-final-checks.json
records every command and exit code, including the nonzero three-engine
comparison result.

Reproduce the focused checks:

    zig build test-datagram-feedback test-receive-feedback test-recovery protocol-bench -Doptimize=ReleaseFast --summary all
    zig build test-all -j1 --summary all
    python3 -B bench/protocol/benchmark_tests.py
    python3 -B bench/protocol/fragment_relay_tests.py
    python3 -B bench/protocol/compare_ddsz.py --before /nav_env/project-z/ddsz-datagram-feedback-held-before --count 20000 --payload 256 --repeats 5 --output /tmp/datagram-feedback-native.json
    python3 -B bench/protocol/fragment_relay.py --wait-ready --count 64 --drops 3 --drop-initial-sample --drop-whole-requests 2 --repeats 3 --domain 50 --output /tmp/datagram-feedback-loss.json
    python3 -B bench/protocol/benchmark.py --skip-build --validate-only --output /tmp/datagram-feedback-interop.json
    python3 -B bench/protocol/benchmark.py --skip-build --repeats 3 --count 20000 --latency-count 500 --payloads 256 --output /tmp/datagram-feedback-three-engine.json
