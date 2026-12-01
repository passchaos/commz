# Writer-driven fragment repair retries

The frozen baseline is 25ae314 in
/nav_env/project-z/ddsz-fragment-progress-before. Its ReleaseFast executable
was copied with an unchanged SHA-256. The benchmark adapter and reference SDK
executables retain the same payload, complete unique-delivery, data ACK and
end-marker ACK gates.

repair-cadence-before.json, logs and trace capture one CycloneDDS 0.10.5
128-sample/65536-byte Drop3 run. It delivered all 128 in 8.052 seconds. The
trace contains 157 fragment requests, with a 2.739 ms median adjacent interval.
65 adjacent requests repeated a sample sequence and accounted for 7.303
seconds of waiting; 89 advancing requests accounted for only 0.556 seconds.
Cyclone's overlapping fragment requests wait for its 100 ms NackDelay.
Completing the ordinary heartbeat progression fixed the earlier missing
delivery gate, but losses of the repair packets still exposed that delay.

The writer now remembers valid NACK_FRAG bitmaps and retries them through
its event-loop deadline. The auxiliary queue holds at most 128 requests,
allocates only after fragment requests, replaces superseded bitmaps, and
allows three automatic retry passes with exponential backoff. Native reader
requests still receive their immediate response when that queue is full.
ACK progress removes requests and supplies an RTT sample only when that ACK
can identify one repair transmission. Smoothed RTT and variation determine
the next delay, bounded from 1 ms to 1 second, starting at 5 ms.

Each event pass has a 256 KiB fragment budget and a 16-request limit.
Large bitmaps retain a cursor, so later fragments are served on subsequent
passes instead of being discarded or continually restarting at the first
fragment. Payload-protected requests resend a complete ciphertext in one
pass because fragments encrypted under different IVs cannot be combined;
one oversized protected sample consumes its own event pass.

ACKs, reader unmatching and writer removal clear the relevant retry state.
The nonblocking data fast path yields to a due retry deadline. A newly
earlier deadline wakes a running event thread. Invalid or expired history
requests are removed, and repair payload/QoS bytes are copied while history
is locked so a concurrent history prune cannot invalidate their storage.
The queue and RTT logic live in src/dds/writer/fragment_recovery.zig;
snapshot and plain/protected repair emission live in fragment_repair.zig.

repair-timer-before.log records the packet regression failing on the
preceding implementation: without a second reader NACK, no repair retry
arrived. repair-timer-after-debug.log records 12 initial checks passing:
bounded capacity/backoff, bitmap continuation, endpoint/ACK cleanup,
unambiguous RTT samples and real UDP retry/ACK cancellation. The subsequent
protected packet regression reconstructs all encrypted fragments, decrypts
both the initial and timed repair, checks the original INFO_TS, confirms
ACK cancellation, and initially checked each retransmission as a separate
complete ciphertext. That was insufficient to prove mixed-loss recovery.

The initial five-round comparison, repair-timer-recovery.json, passed all
20 attempts. Cyclone's median final reception improved from 8.388 to 1.249
seconds. Its current attempts ranged from 1.214 to 1.716 seconds. The initial
source is retained as repair-timer-initial-source.patch over 25ae314.

The larger 512-sample comparison in repair-timer-wide.json preserves all
eight conditions. FastDDS passed Drop2/Drop3/Drop5 and no injected loss.
Cyclone passed Drop3/Drop5/no injected loss, but Drop2 timed out after only
122 received samples. The separate repair-timer-periodic-before trace
received 120 samples, with 202 fragment requests; 92 requested two fragments
and 110 requested one. Same-sequence intervals consumed 8.928 seconds.

The Drop2 LCG selects alternating packet phases. Repeating an even number
of requested fragments in the same order can keep losing the same fragment.
Automatic repair passes now alternate forward and reverse fragment order.
The deterministic raw packet regression keeps the loss selector enabled,
accepts either initial phase, and requires both requested fragments within
the existing retry bound.

Complementary protected loss also exposed a genuine ciphertext-consistency
defect: retaining old fragments and filling the missing fragment from a new
encryption IV fails GCM authentication. Both timed and ordinary ACKNACK repair
paths reproduced it. Pending protected requests now retain one immutable
ciphertext, and all repair senders reuse it. A separate lock protects payload
nonce allocation across application writes and repairs.

Ciphertexts are owned by the pending queue and copied for senders under its
lock. ACKs, cancellation and retirement free them; the last retry retains its
ciphertext through the send callback. Refreshing a reader request during that
callback keeps its state alive. Cached ciphertext has a 64 MiB budget, with
one oversized sample allowed on its own. The plain-data path allocates no
ciphertext storage.

repair-timer-corner-before.log retains the first complementary-loss failure
and the first phase assertion, which assumed one specific initial LCG phase.
repair-timer-corner-before-corrected.log accepts either initial phase and
reproduces all three defects: periodic repair phase, mixed timed ciphertext,
and mixed ACKNACK ciphertext. It reports 14/17 passing checks. The complete
pre-fix source is repair-timer-corner-source.patch over 25ae314.
repair-timer-corner-after-debug.log reports the same 17/17 checks passing.

The repeat runner now accepts --repeats and --fragmented-only, reverses
reader and variant order on alternating rounds, preserves all failures, and
keeps the default single-round eight-attempt comparison. Every successful
attempt still requires full payload validation, all requested unique
samples, no duplicates and both ACK barriers. Failed attempts have no valid
timing metric. Reference transport remains UDPv4 without shared memory or
data sharing, and both Zig library/adapter modes must be ReleaseFast.

The final ReleaseFast packet, queue-ownership and concurrency checks passed
19/19 in repair-timer-corner-after-release.log. The final original workload
comparison is repair-timer-recovery-final.json and its logs: 40/40 successful
attempts, including five repeats per variant, reader and payload.

| Reader / payload | Before median | Final median | Valid attempts |
| --- | --- | --- | --- |
| FastDDS / 256 B | 32.7 ms | 32.8 ms | 5/5 each |
| FastDDS / 65536 B | 39.8 ms | 28.5 ms | 5/5 each |
| Cyclone / 256 B | 314.1 ms | 646.2 ms | 5/5 each |
| Cyclone / 65536 B | 7.331 s | 1.249 s | 5/5 each |

The final Cyclone fragmented case improves its median by 5.87 times,
with final results ranging from 0.857 to 1.813 seconds. The small Cyclone
case instead slows down in this comparison and remains an unresolved
performance issue. Both variants' separate small-sample diagnostics are
retained in repair-timer-small-trace.json, logs and the before/after traces.
They received the same 1549 user DATA submessages, including 548 RTPS-level
duplicates, while repairing successive 128-sample NACK windows and waiting
for repeat requests. Those traces used verbose logging and are diagnostic
evidence, not additional performance measurements.

repair-timer-wide-final.json and its logs retain all eight final
512-sample/65536-byte conditions. All passed full delivery and both ACK
barriers. Cyclone's previously failing Drop2 condition completed in
4.119 seconds; Drop3, Drop5 and no injected loss completed in
4.783 s, 1.813 s and 73.8 ms. FastDDS completed those conditions in
156.7, 73.1, 59.2 and 26.8 ms respectively.

These establish concrete fragmented recovery gains and a periodic-loss
correctness repair under the recorded topology. They do not establish the
industry's strongest overall DDS performance. The small-sample recovery
slowdown and the remaining pinned-thread latency/aggregation gaps still
require improvements.

The complete final Debug suite passed 432 unit tests (one skipped) and all
210 integration tests in repair-timer-final-debug.log. Ordinary all-engine
reliable throughput and ping-pong passed 18/18 cases in
repair-timer-validation.json and its logs.

Reproduce the final repeated original workload comparison:

    zig build protocol-bench -Doptimize=ReleaseFast
    python3 bench/protocol/check_recovery.py \
      --before /nav_env/project-z/ddsz-fragment-progress-before \
      --repeats 5 --domain 140 --output /tmp/repair-timer-recovery.json
