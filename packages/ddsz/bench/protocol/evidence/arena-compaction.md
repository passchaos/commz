# Reader arena compaction and owned-buffer safety

The reader previously requested compaction whenever its arena exceeded
16 MiB, even if the consumed prefix was tiny and most bytes were still live.
On a large live queue, alternating one take with one receive could repeatedly
move the remaining payloads while holding the participant lock. Opportunistic
compaction now retains the existing 4096-entry reclamation cadence and, above
16 MiB, moves arena bytes only when the known dead prefix is at least as large
as the retained suffix. An owned-buffer entry has no arena offset, so its
presence at the front defers byte-based compaction to the metadata cadence.

The relocation helper also fixes mixed owned/arena queues: it finds the first
live arena entry, skips owned buffers during offset rebasing, and reclaims all
arena bytes when the remaining entries are owned buffers. The old first-entry
offset calculation could retain dead arena bytes when an owned buffer led
the queue, or subtract a positive arena base from an owned entry's zero offset.
Queue order preserves arena append order, including after masked removals and
loan-prefix extraction. Policy and relocation logic with nearby tests are in
`src/dds/reader/compaction.zig`.

Both compared binaries report a ReleaseFast adapter and DDS library with Zig
0.16.0. Baseline `00b14f5` was frozen in a detached worktree and its existing
release binary copied with an identical SHA-256. Five repetitions alternate
baseline and modified binaries, reversing their order every repetition.
Settings remain two processes on CPUs 12/13, UDP loopback, 4096 payload bytes,
50000 reliable samples, KEEP_ALL/32768 samples, and the same receive threads.
All 20 attempts completed with zero payload errors, loss or duplicates:
1000000 validated deliveries. Source and executable fingerprints are in
`arena-compaction.json`; every peer log is in `arena-compaction.logs/`.

| Mode | Before median (samples/s) | After median (samples/s) | Geometric mean of paired after/before ratios |
| --- | ---: | ---: | ---: |
| Single | 7644 | 8692 | 0.976 |
| Aggregated | 10651 | 10409 | 1.021 |

This workload did not demonstrate a stable end-to-end throughput gain.
Reliable single-case ranges were 6946–16114 samples/s before and 6257–11790
after. Removing repeated compaction on large live queues and fixing mixed
buffer offsets does not resolve the transport recovery and handoff gaps.

The first implementation used a larger dead-prefix threshold and scanned all
live queue entries to locate the arena base. Its five-round comparison also
validated 1000000 deliveries, but had no stable throughput gain (single medians
10205/10400; aggregated medians 16016/15311). That complete attempt and its
exact helper source are retained as `arena-compaction-initial.json`,
`arena-compaction-initial.logs/` and `arena-compaction-initial-source.zig`.
The final implementation stops at the first arena entry and preserves the
original metadata reclamation cadence.

Final verification passed 406 unit tests (1 skipped), 210 integration tests,
and both standalone helper tests in Debug and ReleaseFast. All nine engine
pairings passed reliable throughput/ping-pong validation in domain 208;
`compaction-final-validation-fresh.json` retains that evidence. An earlier
domain-205 validation stopped at a ddsz-to-FastDDS ACK timeout after two valid
cases and is preserved in `compaction-final-validation.json` and logs. Fresh
domain controls in `compaction-domain-audit.json` passed with both the frozen
baseline and modified binary. The cause of that timeout is not established.
`compaction-validation.json` retains the earlier implementation's successful
pairing validation.

Reproduce from baseline `00b14f5`, building both libraries with ReleaseFast:

```sh
git worktree add --detach ../ddsz-compaction-before 00b14f5
(cd ../ddsz-compaction-before && zig build protocol-bench -Doptimize=ReleaseFast)
zig build protocol-bench -Doptimize=ReleaseFast
python3 bench/protocol/compare_ddsz.py --before ../ddsz-compaction-before \
  --payload 4096 --count 50000 --repeats 5 --output /tmp/arena-compaction.json
```

The protocol audit found a separate existing defect: user HEARTBEAT counts
are derived from the next sample sequence and HEARTBEAT_FRAG counts from the
fragmented sample sequence. Repeated sends at an unchanged sequence therefore
reuse counts; FastDDS 3.6.2 `WriterProxy::process_heartbeat` rejects counts
that do not advance. This will be verified and fixed separately; this report
does not assign it as the cause of the observed domain-205 timeout.
