# Whole-sample reliable repair scheduling

The frozen baseline is c39fb73 in
/nav_env/project-z/ddsz-sample-recovery-before. Its existing ReleaseFast
protocol executable was copied with an unchanged SHA-256. Library and
adapter modes both report ReleaseFast with Zig 0.16.0.

The preceding fragment-only scheduler fixed fragmented Drop3 recovery and
periodic Drop2 loss, while the 256-byte Cyclone workload had a recorded median
slowdown from 314 to 646 ms. Its before/after diagnostics showed whole-sample
NACKs waiting for roughly 100 ms repeat intervals. Both traces received the
same 1549 user DATA submessages including 548 RTPS duplicates. This pointed to
whole-sample recovery as the next path to improve.

sample-recovery-before.log records two raw UDP regressions failing on
c39fb73: repair DATA and its HEARTBEAT arrived in different datagrams, and
there was no automatic repair after the observer sent only one ACKNACK.

The existing bounded retry queue now supports whole samples and fragments.
It remains limited to 128 pending requests, three automatic retry passes,
RTT-based delay and exponential backoff. The queue module is now
src/dds/writer/recovery.zig. Due samples for the same writer/reader are
collected into batches under a 256 KiB send budget. Requests for another
reader or a future deadline remain pending.

src/dds/writer/sample_repair.zig owns the ACKNACK response, timed whole-sample
snapshot and repair batching. It copies payload/QoS storage while history is
locked, retains the original source timestamp and sample key metadata, and
rejects requests from unmatched reader identities. ACK progress and
unmatching use the same queue retirement paths as fragmented recovery.

Repair packets append their ordinary heartbeat to DATA when the budget
permits. Tight datagram budgets use a separate heartbeat, and oversized
samples retain their existing fragmentation path. Every physical packet
still passes through the existing outgoing-loss selector.

Payload-protected whole samples populate and reuse the same immutable
ciphertext cache as fragment repairs. A concurrent encoding proposal uses
the ciphertext already installed for that reader/sample. Send buffers are
owned independently of cached storage, so ACK retirement cannot invalidate
an in-flight repair.

The initial combined sample/fragment Debug checks passed 21/21 in
sample-recovery-after-debug.log. Additional checks cover datagram budget
splitting, small-sample retries with fragmentation disabled, unmatched
reader identities, reader-specific batch selection and immutable cache
proposal handling.

Every cross-engine comparison continues to require complete payload
validation, all requested unique samples, zero duplicates, data ACKs and
end-marker ACKs. The workload, UDPv4 transport, shared-memory/data-sharing
exclusion, CPUs 12/13 and ReleaseFast build gates are unchanged. All failures
and intermediate experiments are retained; failed cases have no valid
performance metric.

The initial five-round comparison is sample-recovery-comparison.json, with
40/40 successful attempts. It improved Cyclone 256-byte recovery from a
769 ms median to 28 ms, but FastDDS 256-byte recovery slowed from 41.6 to
50.6 ms. All eight initial larger checks in sample-recovery-wide.json passed.
The exact initial source is retained in sample-recovery-initial-source.patch
over c39fb73.

The queue initially retired only cumulative ACK prefixes. Covered zero
bits in a subsequent ACKNACK no longer request those samples, so continuing
their auxiliary retries wastes repair traffic. The final implementation
retires only whole-sample requests covered by those zero bits; the cumulative
history acknowledgment watermark is unchanged. Requests outside that bitmap,
fragment requests and other readers retain their previous state.

sample-recovery-selective-release.log reports all 27 final packet, queue and
protection checks passing with a ReleaseFast benchmark build. The final
five-round comparison is sample-recovery-selective-comparison.json: all 40
attempts passed complete delivery and both acknowledgment barriers.

| Reader / payload | Before median | Final median | Successful attempts |
| --- | --- | --- | --- |
| FastDDS 3.6.2 / 256 B | 33.1 ms | 26.9 ms | 5/5 each |
| FastDDS 3.6.2 / 65536 B | 27.9 ms | 32.3 ms | 5/5 each |
| CycloneDDS 0.10.5 / 256 B | 608.7 ms | 11.8 ms | 5/5 each |
| CycloneDDS 0.10.5 / 65536 B | 1.035 s | 428.1 ms | 5/5 each |

Cyclone small-sample recovery improves by 51.6 times in the recorded final
comparison, with final results ranging from 7.9 to 91.0 ms. Its fragmented
median improves by 2.42 times. FastDDS small-sample recovery also improves,
while its fragmented median remains slower. Before/after fragmented ranges
overlap (22.3–45.5 ms and 24.3–35.9 ms), so this experiment does not establish
general throughput leadership or a stable fragmented gain for that reader.

An unrelated hetu build was observed during the final recompilation; it was
left running. Before the final comparison, no Zig compiler processes remained.
All comparisons preserve original sample counts, CPU affinity, payload
checks and timeout gates.

sample-recovery-selective-wide.json records all eight final larger
512-sample/65536-byte checks passing at Drop2/Drop3/Drop5 and no injected loss.
Cyclone completed those in 1.827 s, 882.0 ms, 625.8 ms and 56.8 ms. FastDDS
completed them in 173.7, 78.1, 49.7 and 24.6 ms.

Ordinary all-engine reliable throughput and ping-pong passed 18/18 cases
in sample-recovery-validation.json. The final complete Debug suite passed
440 unit tests (one skipped) and all 210 integration tests in
sample-recovery-final-debug.log.

Reproduce the final original workload comparison:

    zig build protocol-bench -Doptimize=ReleaseFast
    python3 bench/protocol/check_recovery.py \
      --before /nav_env/project-z/ddsz-sample-recovery-before \
      --repeats 5 --domain 60 --output /tmp/sample-recovery.json
