# Checked UDP protocol comparison

This harness uses two processes for every engine, a shared final XCDR2 frame
(`uint64 seq`, `uint64 sent_ns`, `sequence<octet> payload`), UDPv4 loopback,
32768-byte datagram budget and 32768-sample KEEP_ALL history. Shared-memory
transport and data sharing are disabled. Receivers validate the complete
payload pattern and use a sequence bitmap to count unique deliveries, loss,
duplicates and reordering. Reliable cases require complete delivery and an
acknowledgment barrier. Latency validates reply sequence and timestamp and
excludes 500 warmup exchanges.

Reliable throughput also waits for acknowledgment of one end marker, and
receivers remain available for 500 ms after that marker so the control exchange
can finish. The data ACK timeout remains 10 seconds. Payload checks, required
delivery counts and the publisher-start-to-final-reception interval are
unchanged. Best-effort throughput sends ten end markers.

`payload_bytes` is the vector length; serialization adds 24 bytes including
encapsulation. Throughput uses publisher start to final valid reception on the
shared host's CLOCK_MONOTONIC, including queued transport work. Delivery rate
is received unique samples divided by that interval, separately from writer
submission time. Best-effort loss is reported and never counted as delivered.

Single mode disables aggregation. Aggregated mode flushes application bursts
of 32 using ddsz explicit RTPS batches, CycloneDDS writer batching and FastDDS
asynchronous publication. These native mechanisms differ; results record the
mode and do not imply equal datagram counts. ddsz supplies the pre-serialized
frame, FastDDS uses the checked custom serializer, and CycloneDDS uses its
IDL-generated codec. Codec/framing costs remain part of the API path.

All threads of each process inherit one pinned CPU. This exposes each stack's
background-thread handoff costs. The runner rotates engine order across
repetitions and records source/binary fingerprints, revisions, CPU affinity,
load, settings and raw peer logs. Measurements run after builds finish.

```sh
zig build protocol-bench -Doptimize=ReleaseFast
zig-out/bin/ddsz-protocol-bench --build-info
python3 bench/protocol/benchmark.py --validate-only --output /tmp/protocol-valid.json
python3 bench/protocol/benchmark.py --repeats 3 --count 100000 \
  --latency-count 5000 --payloads 256,1024,4096 --output /tmp/protocol-results.json
```

The runner builds the adapter and imported DDS library with ReleaseFast.
`--build-info` reports both module modes and the Zig version; performance
runs, including `--skip-build`, reject a DDS library built in another mode.
Correctness-only validation records the modes without requiring ReleaseFast.
Performance runs preserve failed attempts alongside valid results, continue
the remaining cases, and exit nonzero if any case failed. Failed attempts are
never assigned a throughput or latency metric.

References: FastDDS 3.6.2 commit `39303846fb8534ef69fa65f9fa4bcc9e6a7c995a`
and CycloneDDS 0.10.5 from ROS 2 Humble. Validation passed all nine engine
pairings for reliable throughput and ping-pong; raw evidence is in
`evidence/validation.json` and its logs. `evidence/baseline.json` records the
first complete 256-byte diagnostic comparison at ddsz `d180058`. That run
used `zig build`: the adapter was ReleaseFast, but the imported DDS library
was Debug, while the C++ peers used optimized builds. It is not a release
cross-engine comparison. Release measurements must build the library with
`-Doptimize=ReleaseFast` as well.

At 50000 samples, the initial diagnostic measured ddsz reliable delivery at
about 11.7k/s single and 13.4k/s aggregated; best-effort aggregation lost
33840 samples. The pinned background-thread ping-pong path measured 420/620
us p50 for best-effort/reliable. These expose behavior in that Debug library
configuration. Its optimized CycloneDDS peer measured 153k/s and 356k/s,
with roughly 17/16 us p50 latency, but the differing library build modes
prevent using those ratios as release performance evidence. Older figures in
`bench/RESULTS.md` use different layouts and drain paths.

The unkeyed SampleInfo rank optimization and five alternating before/after
runs are documented in `evidence/rank-fast-path.md`. This isolates the code
change with identical build modes and transport settings; it does not fix the
build-mode mismatch in the earlier cross-engine diagnostic.

`evidence/release-comparison.md` documents the subsequent full ReleaseFast
comparison: 126 attempts, 116 valid results and 10 explicit failures. All
ddsz reliable throughput cases completed with full delivery, but aggregation,
large-payload recovery, best-effort loss and pinned background-thread latency
remain significant gaps in that run. The complete results and every peer log
are retained.

Later work supersedes several of those gaps and is the reference for current
numbers: `evidence/receive-throughput.md` (equal 8 MiB buffers, latency,
throughput, fan-out, discovery scaling, fragmented payloads),
`evidence/multiwriter.md` (interleaved writers and the synchronized start
barrier), `evidence/secured-receive.md` (secured participants on the
application receive path) and `evidence/head-comparison.md` (the current
one-repetition pinned two-process comparison at `827c9ab`; it no longer shows
the old pinned-latency or single-mode reliable-throughput gaps, and its
aggregated 256 B reliable case delivers every sample after the reactor spin
fix). `evidence/inflight-window.md` records the unacknowledged-byte pacing
that followed at `e005b20`: aggregated reliable throughput reaches
719k/1.40M/364k samples/s at 256 B/1 KiB/4 KiB (previously 223k/71k/64k) with
late samples falling from 3/85/255 to 1/0/1, and latency is unchanged.
`evidence/ack-feedback.md` records the follow-up at `e5fadec`: ACK bitmaps
and serials are built only when feedback is emitted, datagrams no longer
zero a 2.7 KiB feedback batch, and application takes extend the reactor
lease. Aggregated reliable throughput is 1.91M/1.15M/474k samples/s (versus
719k/1.40M/364k in the previous run; 256 B and 4 KiB improve and 1 KiB is
within the loaded host's spread), ddsz leads every reliable case, and pinned
ping-pong is 6.8 us p50. `evidence/ack-feedback-3rep.md` repeats the
comparison three times with rotated engine order on otherwise idle pinned
cores: reliable medians are 439k/392k/301k samples/s single and
2.34M/1.39M/614k aggregated, with 6.6/6.9 us best-effort/reliable p50
latency. Best-effort loss under a burst that outruns the host's UDP receive
ceiling remains open.

`evidence/arena-compaction.md` records the subsequent reader compaction and
mixed-buffer safety change. Both experimental variants preserve their complete
comparisons. The final five-round 4096-byte comparison delivered every sample,
but did not show a stable end-to-end throughput gain.

`evidence/heartbeat-counts.md` documents the transmission-serial repair and
cross-vendor deterministic-loss checks. Small-sample recovery improved and
all ordinary reliable pairings passed; fragmented-loss recovery remained a
failing gate and its full evidence is preserved. The adapter's optional final
`drop_every_n` argument defaults to zero. `check_recovery.py` exercises that
hook with identical adapter sources and explicit failure accounting.

`evidence/fragment-routing.md` records the follow-up NACK_FRAG locator and
source-time repair. FastDDS fragmented-loss recovery passed after that fix.
CycloneDDS still exposed a first-heartbeat synchronization gap, with raw
traces and failed delivery accounting preserved for the next protocol change.

`evidence/initial-heartbeat.md` follows the volatile-reader join baseline and
fragment repair progression. It retains the initial attempts, the comparison
with identical reliable end-marker handling, and the failed fragment-heartbeat
packing experiment. The loss selector uses the existing seeded LCG and drops
when its state modulo `drop_every_n` is zero; `drop_every_n=3` selects roughly
one third of outgoing user packets.

The writer-driven retry, periodic-loss ordering and protected-ciphertext
consistency work is documented in evidence/repair-timers.md. Its final
comparison includes five alternating rounds of the original workloads,
larger 512-sample cases at several loss rates, raw negative regressions and
all failed intermediate experiments. The small Cyclone workload's measured
slowdown is retained alongside the fragmented recovery improvement.

evidence/sample-recovery.md records the subsequent whole-sample retry
scheduler, repair DATA/HEARTBEAT grouping, covered-zero-bit retry retirement,
and checked c39fb73 comparisons. It retains both the initial experiment and
the final results, including the remaining FastDDS fragmented timing gap.

evidence/fragment-feedback.md records receive-window-safe HEARTBEAT_FRAG
feedback, independent NACK_FRAG serials, ordinary ACKNACK fragment selection
and bounded reader retries. Its independent UDP relay drops repeated real
SDK fragments and records feedback counts. It retains the initial Cyclone
request-loop failures and the intermediate FastDDS timeout alongside the
final complete recovery checks and zero-fragment-feedback checks without
injected loss.

evidence/sample-feedback-retries.md follows the receive-side whole-sample
ACKNACK retry work. Its explicit relay readiness barrier makes reverse-path
loss observable. Five alternating SDK comparisons retain all 20 attempts,
alongside larger mixed-loss checks, ordinary traffic, and the remaining
ordinary batched-delivery outlier.

evidence/datagram-feedback.md follows that ordinary burst concern with real
multi-DATA packet regressions, message-scoped ACKNACK coalescing, protected
feedback checks, alternating before/after delivery and owned reader UDP socket
observations. It also retains and reproduces the relay readiness queue capacity
failure for 64 large samples and verifies the corrected bounded queue.

For ping-pong, the driver retains Pong's endpoints until Ping completes its
final reply checks, then closes Pong's stdin to release the adapter. This
keeps endpoint teardown outside RTT accounting and leaves all payload,
sequence, count and timeout gates intact. benchmark_tests.py exercises both
successful release and sender-failure cleanup with controlled processes.

`DDSZ_BENCH_APP_POLL=1` or `=0` forces ddsz's application-thread receive path on
or off through the normal `takeInto` API; leaving it unset uses the library
default, which enables that path for unsecured participants.
`DDSZ_BENCH_SOLO=1` stops the reactor after endpoints match so a diagnostic run
measures application-only reception. `DDSZ_BENCH_PARTICIPANT_ID` and
`DDSZ_BENCH_EXPECT_MATCHES` let fan-out runs assign distinct participant
indices and make the writer wait until all subscribers have matched.
`DDSZ_BENCH_KEEP_LAST=1` switches the adapters' writers to KEEP_LAST depth 1
for history-policy comparisons.
`DDSZ_BENCH_SEQ_BASE`, `DDSZ_BENCH_TOTAL` and `DDSZ_BENCH_MULTI_WRITERS` let
several writer processes feed one reader with disjoint sequence ranges, and
`DDSZ_BENCH_START_NS` makes them start at the same monotonic instant. `DDSZ_BENCH_RCVBUF=<bytes>` sets the same
requested receive buffer on all three adapters; unset keeps the historical
4 MiB used for the conservative equal-footing comparison.
`DDSZ_BENCH_ACK_US=<microseconds>` overrides ddsz's reader ACK interval
(default 1000 us) for diagnostics; shorter intervals increased ACK traffic and
slowed the aggregated reliable cases, so the default stays.
Every ddsz actor reports the requested mode; receivers also report actual
application-polled datagrams, queue peak and rejected samples. The UDP socket
buffer and history settings remain the same. evidence/nonblocking-poll.md
retains the kernel-drop diagnosis, buffer concurrency regression and
alternating mode/version comparisons with identical adapters.

evidence/reactor-spin.md follows the remaining reliable ping tail with an
isolated spin probe, lease-resumption regression and final mode/version
measurements. It also preserves the NACK_FRAG serial-order failure exposed
by concurrent application/reactor feedback and verifies ordered emission.
Its narrower reliable tail improvement is reported alongside throughput
regressions, kernel burst losses and all failed peer attempts.
