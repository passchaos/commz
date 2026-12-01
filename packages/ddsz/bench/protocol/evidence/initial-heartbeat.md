# Volatile join synchronization and fragment repair progression

The preceding locator fix at `ee26e65` left CycloneDDS fragmented-loss
recovery failing. Its first ordinary heartbeat could advertise sequences that
were already written after the reader matched. CycloneDDS 0.10.5 establishes
the volatile reader's starting point from that first heartbeat's `lastSN + 1`,
so those live sequences could be skipped even while the writer reported ACKs.

A reliable volatile match now freezes its join sequence. Every ordinary
heartbeat advertises an empty join baseline before the live history range in
the same datagram until the first live sample is acknowledged. A lost datagram
loses both advertisements. Transient-local readers retain their ordinary
history advertisement. `src/dds/writer/heartbeat.zig` holds the shared range
snapshot and serialization; raw UDP regressions sit beside it in
`initial_heartbeat_tests.zig`.

`initial-heartbeat-before.log` rejects the old live-only advertisement.
`initial-heartbeat-after-debug.log` and `initial-heartbeat-after-release.log`
retain the initial/late/durable reader packet checks and ACK clearing checks.

The first SDK comparison also exposed a benchmark control problem: a lost
reliable end marker blocked later markers, and the publisher exited without
waiting for marker ACKs. Both ddsz and the C++ adapters now send one reliable
marker, wait for its ACK, and keep the receiver alive for 500 ms after the
marker. The data ACK timeout remains 10 seconds; the measured interval ends at
the last valid data reception. Payload and complete unique-delivery checks
are unchanged. The frozen baseline uses exactly the same adapter source.

All preceding attempts are retained:

- `initial-heartbeat-recovery.json` and its logs preserve the first comparison.
- `initial-heartbeat-recovery-controlled.json` and its logs preserve the
  comparison with identical end-control handling. Small samples and FastDDS
  fragmented samples passed; Cyclone fragmented delivery still timed out.
- `initial-heartbeat-recovery-packed.json` and its logs preserve the attempt
  to combine selective DATA_FRAG repair with HEARTBEAT_FRAG. The four current
  small/FastDDS cases passed, but Cyclone received only 87 of 128 fragmented
  samples and the writer hit the ACK timeout. This experiment failed.
- `initial-heartbeat-packed-cyclone.json`, logs and trace preserve a separate
  128-sample diagnostic. Its application received 100 samples; 116 fragment
  requests had a median interval of 100.055 ms, and 92 adjacent intervals
  exceeded 45 ms.

Cyclone's `q_receive.c` handles HEARTBEAT_FRAG scheduling for the newest
advertised sequence. Completing an older partial sample can leave that
heartbeat with no interested reader, without immediately scheduling a request
for the next missing sample. Its ACK generator also requires a recent ordinary
or relevant fragment heartbeat before issuing that next request. The trace
shows the resulting waits for later ordinary heartbeats.

Selective repairs now append both HEARTBEAT_FRAG and an ordinary HEARTBEAT
covering the current history. The ordinary heartbeat preserves the join
baseline and requests an ACK, prompting the next missing sample after repair.
When the datagram budget is tight, DATA_FRAG is sent first and both heartbeats
follow in a separate packet. Each packet still uses the loss selector. Raw UDP
checks validate both paths, original INFO_TS, the advertised receive locator,
the heartbeat ranges, and the datagram budget.

`fragment-repair-progress-before-packets.log` retains the failing packet
regression against the fragment-heartbeat-only path. The earlier
`fragment-repair-progress-before.log` records a test compilation error while
adding the flag assertion; that assertion was corrected before the packet
regression ran. `fragment-repair-packing-debug.log` and
`fragment-repair-packing-release.log` retain the earlier packing checks.

All recovery comparisons use ReleaseFast library and adapter builds, the
shared XCDR2 frame, UDPv4 loopback, CPUs 12/13, 256-byte/1000-sample and
65536-byte/128-sample workloads, and the existing seeded outgoing packet loss
selector with `drop_every_n=3`. This selects roughly one third of packets.
Failed attempts have no valid throughput metric. These are recovery
correctness checks and do not establish overall performance leadership.

The final original eight-attempt comparison is
`initial-heartbeat-recovery-progress.json` and its logs. All four corrected
conditions passed. The old Cyclone fragmented condition again timed out,
with only 89 samples received; the corrected variant delivered all 128 in
6.940 seconds and completed both ACK barriers. FastDDS fragmented reception
completed in 32.9 ms. Both corrected 256-byte conditions delivered all 1000.

`fragment-progress-repeat.json` and its logs then repeat the fragmented case
five times per reference reader, preserving all ten attempts. Both readers
passed 5/5 with 640 total unique deliveries each, full payload validation,
zero loss/duplicates, and both ACK barriers:

| Reader | Passed | Time to final reception, min / median / max |
| --- | --- | --- |
| FastDDS 3.6.2 | 5/5 | 29.1 / 34.6 / 38.7 ms |
| CycloneDDS 0.10.5 | 5/5 | 7.208 / 8.432 / 9.234 s |

The Cyclone case now passes the existing 10-second ACK gate in these runs,
but its recovery time still leaves little margin and remains a performance
gap. Larger loss workloads and broader loss distributions require their own
checks before extending that claim.

`fragment-repair-progress-release.log` records the 15 heartbeat and six
fragment repair checks passing in ReleaseFast together with the benchmark
build. `initial-heartbeat-validation.json` and its logs record all nine
ordinary engine pairings passing reliable 1000-sample throughput and
50-exchange ping-pong after 500 warmups: 18/18 successful cases, no failures.
The final complete Debug suite in `initial-heartbeat-final-debug.log` passed
419 unit tests (one skipped) and all 210 integration tests.

Reproduce the strict original comparison with:

```sh
zig build protocol-bench -Doptimize=ReleaseFast
python3 bench/protocol/check_recovery.py \
  --before /nav_env/project-z/ddsz-initial-heartbeat-before \
  --output /tmp/initial-heartbeat-recovery.json
```

The frozen baseline is `ee26e65` with the same current benchmark adapter;
the JSON records exact source, build, executable and reference-library
fingerprints for both variants.
