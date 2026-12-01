# Reliable reader fragment feedback and bounded recovery

The reliable reader now preserves the actual receive window when answering
HEARTBEAT_FRAG and uses independent, increasing NACK_FRAG transmission
counts. Partial samples receive fragment requests from ordinary ACKNACK
feedback as well. Assembly-owned deadlines recover repeated fragment loss
without waiting for a writer's periodic HEARTBEAT.

The frozen production baseline is e539add in
/nav_env/project-z/ddsz-fragment-feedback-before. Its benchmark adapter has
the same relay routing as the final adapter; its DDS protocol code is
unchanged. The final JSON manifests record the working tree before commit,
source hashes, ReleaseFast adapter/library modes, binary hashes and SDK
shared-library hashes.

FastDDS 3.6.2 reference source is /tmp/ddsz-fastdds-reference, revision
39303846fb8534ef69fa65f9fa4bcc9e6a7c995a. Its ReaderProxy::process_nack_frag
accepts only counts larger than its previous count. CycloneDDS 0.10.5 source
is /tmp/cyclonedds-src; the adapter uses /opt/ros/humble libraries. Its
ddsi_acknack.c cuts an ACKNACK bitmap at the first partial sample and
requests fragments for that sample. These behaviors motivated the changes.

## Protocol behavior and ownership

src/dds/reader/fragment_feedback.zig owns response selection, whole-sample
request truncation, missing-fragment bitmaps and retry dispatch. ACK bases
come from ReliableRxState; a fragment advertisement cannot acknowledge an
earlier missing sample. Completed samples receive a positive ACK when that
policy is enabled. A partial sample requests only advertised fragments,
with a 256-bit limit, and waits when the entire advertised prefix is present.
Directed HEARTBEAT_FRAG selects the addressed enabled reliable reader.

ACKNACK and NACK_FRAG have separate transmission counters. Both advance
before sending, starting at one, and wrap through the shared RTPS count
helper. SEDP endpoint rebuilding preserves the NACK_FRAG counter alongside
the receive window. The new wire-level refresh regression originally failed
with expected count one, found zero; after preserving the counter, the next
NACK_FRAG carries count two. Its negative result is retained in
fragment-feedback-sedp-refresh-before.log, and the corrected 29/29 checks
are in fragment-feedback-refresh-debug.log.
Feedback retains discovered locator routing and reader key material.
An ACKNACK containing a partial sample is cut before that sample, keeping
its original base, and a bounded NACK_FRAG requests the missing fragments.
The earlier whole samples remain requested and the partial sample remains
unacknowledged.

src/dds/reader/fragment_feedback_retry.zig owns deadline state inside each
FragmentAssembly. Observed DATA_FRAG ranges can expose a hole before any
HEARTBEAT; the reader waits 20 ms to allow reordering before requesting it.
After a request there are at most three automatic repeats per unchanged
fragment state, at 20/40/80 ms intervals. Actual receive progress or a larger
advertised range renews the budget. Each event-loop pass services at most
16 assemblies. Completed, expired or removed assemblies cancel their
deadlines. Timed requests preserve the reader target, advertised prefix,
source fallback and submessage protection.

FragmentAssembly also caches the contiguous received prefix. mark() updates
it across reordered fragments, so repeated gap detection on ordinary
in-order traffic avoids scanning the prefix again for every DATA_FRAG.
Pool acquisition constructs fresh feedback and prefix state.

## Independent loss relay and strict gates

fragment_relay.py forwards real SDK UDPv4 datagrams unchanged. The benchmark
receiver advertises the relay port after binding its actual participant-1
socket, and sends feedback through the relay. The SDK participant-0 receive
port follows the standard mapping. This routing is confined to the benchmark
adapter and adds no production fault-injection API.

The relay drops the first N datagrams containing fragment 2 of every RTPS
sample, including the end marker. Its bounded packet log records headers,
fragment ranges, feedback counts, packet hashes and drop decisions. It never
creates synthetic protocol messages. Final loss checks require every sample
and end marker to be targeted and repaired, repeated real NACK_FRAG requests
to be observed, and per-reader/writer NACK_FRAG counts to advance.

All runs retain full payload/sequence checks, zero duplicate application
samples, complete delivery, the 10-second data ACK barrier, the separate
10-second end-marker ACK barrier and receiver timeout. The receiver lingers
500 ms after the end marker. Payloads are 65536 application bytes plus the
24-byte Frame envelope. SDK fragmentation sizes are recorded in wire logs;
FastDDS uses its own fragmentation under the 32768-byte datagram limit,
and Cyclone uses 31000-byte fragments. CPUs are 12/13, shared memory and data
sharing are disabled, and both ddsz build modes are ReleaseFast.

This relay experiment assigns no throughput metric. Its recorded delivery
elapsed time runs from the sender's first write timestamp to the last data
sample received; it excludes discovery, end-marker delivery and linger.
It is diagnostic recovery timing. Overall feature and performance leadership
still requires broader, controlled cross-engine evidence.

## Results and preserved failures

fragment-feedback-before.log records all seven initial packet regressions
failing on the old handler. fragment-feedback-after-debug.log records those
passing after the initial repair. The additional fixture compilation and
QoS pairing errors are retained in the matching failure logs and corrected
in the final verification.

fragment-feedback-relay-before.json records the frozen e539add behavior.
FastDDS delivered all 16 samples after two drops per targeted fragment, at
3.008 s. Cyclone stopped with zero delivered samples: a NACK_FRAG count of
one was followed by a whole-sample request loop. The relay reached its
100000-packet log bound and the SDK write failed. Both peer logs and the
complete packet log are retained.

fragment-feedback-relay-initial.json retains the initial serial/window fix:
FastDDS delivered at 3.007 s, while Cyclone still entered the whole-sample
request loop. Its original wire_log names predate lossless compression;
append .gz to those two packet-log paths. Decompression was verified against
the original bytes before replacing the uncompressed files.

fragment-feedback-relay-no-timers.json retains the next implementation,
with ordinary-heartbeat fragment selection: all six repeated attempts passed.
Cyclone delivered in 29.7/36.6/40.8 ms. FastDDS slowed to
6.015/6.013/6.094 s. fragment-feedback-no-timers-source.patch preserves that
source over e539add. Its Debug suite passed 457 unit tests (one skipped) and
210 integration tests; all 47 optimized feedback/recovery checks passed.

The larger experiment in fragment-feedback-relay-no-timers-wide.json
exposed the remaining problem. With 64 samples and three consecutive drops
per target fragment, FastDDS reached its unchanged ACK timeout after
delivering only 24 samples. Cyclone completed the workload in 148.5 ms.
That failure led to the receive-side timer and DATA_FRAG gap detection.

The final repeated run is fragment-feedback-relay-final.json. All six
attempts passed complete delivery, both ACK barriers and observable repeated
fragment-feedback counts. Every attempt repaired 17 RTPS samples, including
the end marker, after exactly 34 targeted drops.

| SDK writer / workload | Final delivery elapsed | Outcome |
| --- | --- | --- |
| FastDDS, 16 samples, two drops per fragment | 45.1 / 3036.6 / 47.2 ms | 3/3 passed; 33–45 NACK_FRAG packets |
| Cyclone, 16 samples, two drops per fragment | 33.8 / 30.8 / 27.0 ms | 3/3 passed; 66–68 NACK_FRAG packets |
| FastDDS, 64 samples, three drops per fragment | 102.6 ms | 64/64 delivered; both ACK barriers passed |
| Cyclone, 64 samples, three drops per fragment | 133.7 ms | 64/64 delivered; both ACK barriers passed |

The larger final attempts are in fragment-feedback-relay-wide.json. Each
repaired all 65 samples including the marker after exactly 195 targeted
drops. The packet logs record 255 FastDDS and 390 Cyclone NACK_FRAG responses,
with every observed transmission serial advancing.

The 3.04-second FastDDS repeat remains an unresolved timing outlier. It
passed payload, delivery and both ACK barriers. Its wire log records one
NACK_FRAG for sequence one and two for each later sample; every targeted
fragment was transmitted three times. The log has no per-packet timestamps,
so it cannot establish the cause of the long interval. No slow run was
discarded or replaced, and these three repeats do not establish a stable
general performance gain.

fragment-feedback-relay-no-loss.json records both 64-sample checks with no
injected loss. All samples and both ACK barriers passed, and neither SDK
writer received any NACK_FRAG response. This checks that ordinary complete
fragmentation avoids extra fragment feedback.

Final verification is retained in fragment-feedback-refresh-debug.log
(29/29 feedback/prefix/deadline/lifecycle checks), fragment-feedback-final-release.log
(56/56 optimized feedback/recovery/security checks), and
fragment-feedback-full-debug.log (466 unit tests passed, one skipped;
210 integration tests passed). All nine ordinary engine pairings passed
reliable throughput and ping-pong, 18/18, in fragment-feedback-validation.json.
The independent relay's three UDP/parsing tests also passed.

The successful receiver-timer runs before the final SEDP counter audit are
retained under fragment-feedback-pre-refresh-*. Those six repeats included
FastDDS delivery at 46.8/54.9/50.2 ms and Cyclone at 49.9/30.8/28.2 ms; the
larger cases completed at 95.0/146.4 ms. Their 55 optimized checks and
465-unit/210-integration Debug run are retained with their original source
fingerprints. The final datasets above were rerun after the lifecycle fix.

An unrelated hetu Zig build was observed during compilation and left
untouched. Earlier relay checks ran alongside compilation; their timing is
retained as diagnostic evidence. Final larger and repeated relay checks and
ordinary validation ran after the ddsz optimized build had completed. Source
and binary fingerprints are verified again before saving the checkpoint.

Reproduce the final gates:

    zig build test-all --summary all
    zig build test-fragment-feedback test-recovery protocol-bench -Doptimize=ReleaseFast --summary all
    python3 -B bench/protocol/fragment_relay_tests.py
    python3 -B bench/protocol/fragment_relay.py --repeats 3 --domain 84 --output /tmp/fragment-feedback.json
    python3 -B bench/protocol/fragment_relay.py --count 64 --drops 3 --repeats 1 --domain 82 --output /tmp/fragment-feedback-wide.json
    python3 -B bench/protocol/fragment_relay.py --count 64 --drops 0 --repeats 1 --domain 72 --output /tmp/fragment-feedback-no-loss.json
    python3 -B bench/protocol/benchmark.py --skip-build --validate-only --domain 102 --output /tmp/fragment-feedback-validation.json
