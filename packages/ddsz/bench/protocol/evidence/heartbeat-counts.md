# RTPS transmission serials and reliable recovery

User HEARTBEAT counts were derived from `writer.next_sn` and saturated at
INT32_MAX; HEARTBEAT_FRAG counts were derived from their sample sequence.
Repeating a heartbeat over unchanged history therefore reused the count.
TypeLookup request/reply heartbeats and discovery-server SPDP retries had the
same sequence-derived behavior. FastDDS 3.6.2 `WriterProxy::process_heartbeat`
accepts only a count newer than its previous count, so repeats cannot reliably
drive further repair with those serials.

Writers now maintain independent 32-bit transmission counters. User
HEARTBEAT and HEARTBEAT_FRAG have separate counters protected by the writer's
send lock; TypeLookup request/reply writers and the server-directed SPDP
writer each have their own counters. SEDP and discovery-server control
writers start their transmitted serials at 1. Secure SPDP retains its
existing independent count behavior through the shared helper in
`src/rtps/count.zig`. TypeLookup's reader ACKNACKs also advance independently
of request/reply sequences, including responses to repeated heartbeats.
Their previous heartbeat responses used a constant zero count.

Raw UDP regression tests create a real writer and an ephemeral observer
socket, emit two control packets without advancing the sample sequence, and
parse the resulting RTPS fields. User and fragment tests use a sample
sequence above INT32_MAX. The user test also checks the transmitted count
across the signed representation boundary (INT32_MAX to INT32_MIN).

| Control path | Previous behavior | Corrected UDP observations |
| --- | --- | --- |
| User HEARTBEAT | INT32_MAX, INT32_MAX | 1, 2 |
| HEARTBEAT_FRAG | INT32_MAX, INT32_MAX | 1, 2 |
| SEDP HEARTBEAT | 0, 1 | 1, 2 |
| TypeLookup request HEARTBEAT | 5, 5 | 1, 2 |
| TypeLookup reply HEARTBEAT | 5, 5 | 1, 2 |
| Server-directed SPDP HEARTBEAT | 5, 5 | 1, 2 |
| TypeLookup request/reply ACKNACK | Sequence-derived DATA ACKs / constant-zero heartbeat responses (source audit) | 1, 2 for unchanged processed sequence |

The six original heartbeat regressions failed on the preceding implementation;
`heartbeat-count-before.log` preserves the output. After the fix all eight
packet modes and four associated tests passed in both Debug and ReleaseFast
(`heartbeat-count-after-debug.log`, `heartbeat-count-after-release.log`).
Complete Debug verification passed 414 unit tests (1 skipped) and 210
integration tests. All nine engine pairings passed reliable 1000-sample
throughput and 50-exchange ping-pong plus warmups in
`heartbeat-validation.json` and its logs.

The loss comparison uses the same adapter source and ReleaseFast mode in a
frozen `b3b0588` checkout and the corrected library. It uses the existing
`Config.drop_every_n = 3` hook on outgoing user DATA/heartbeat packets, two
processes on CPUs 12/13, UDP loopback and the common checked XCDR2 frame.
Every valid attempt requires full unique delivery, complete payload checks,
zero duplicates and a writer acknowledgment barrier. Failed attempts have no
valid rate. This is a recovery correctness check, not a throughput benchmark.

| Reader | Payload / samples | Before | Corrected |
| --- | --- | --- | --- |
| FastDDS 3.6.2 | 256 B / 1000 | ACK timeout | 1000 delivered, 32.7 ms to final reception |
| CycloneDDS 0.10.5 | 256 B / 1000 | 1000 delivered, 5.920 s | 1000 delivered, 308.1 ms |
| FastDDS 3.6.2 | 65536 B / 128 | ACK timeout | ACK timeout |
| CycloneDDS 0.10.5 | 65536 B / 128 | ACK timeout | ACK timeout |

`heartbeat-recovery.json` and its logs retain all eight attempts. The recovery
checker exited nonzero because both corrected fragmented-loss cases failed.
The following no-loss controls delivered all eight 65536-byte samples to each
reference reader (`fragment-audit.json` and logs), so the unresolved gate is
fragment repair under loss. These results do not establish that the entire
recovery path or the industry's strongest DDS objective is complete.

The next source-level candidate is `handleNackFrag`: repair DATA_FRAG packets
use the incoming control packet's source address, while the ordinary ACKNACK
repair path resolves the reader's advertised unicast locator. SDK outbound
and receive sockets can use different ports. This needs its own emitted-packet
regression and cross-vendor loss recheck before assigning it as the cause.

Run the counter checks with `zig build test-heartbeats`; add
`-Doptimize=ReleaseFast` for the optimized packet checks. The protocol adapter
accepts an optional final `drop_every_n` argument after the timeout; it defaults
to 0 and reports the value in READY. `check_recovery.py --before <checkout>
--output <json>` records both variants, complete accounting, fingerprints and
all failures, and returns nonzero if any corrected-library case fails.
