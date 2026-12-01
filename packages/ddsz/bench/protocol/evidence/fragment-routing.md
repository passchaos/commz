# NACK_FRAG repair routing and source timestamps

`handleNackFrag` sent repair DATA_FRAG packets to the source address of the
incoming control packet. SDKs may send control packets from a socket whose
port differs from the reader's advertised receive locator. Ordinary ACKNACK
repair already resolved the remote endpoint locator; fragment repair did not.
Both the plain and protected fragment paths now resolve the complete reader
GUID, send repair fragments and HEARTBEAT_FRAG to its advertised locator, and
retain the original cached sample's source timestamp.

An emitted-packet regression uses two real UDP sockets: one advertised as the
reader locator, and a different socket as the NACK_FRAG source. It caches a
sample, requests fragment 2, parses the emitted DATA_FRAG payload and checks
the original INFO_TS value. Before the fix it observed no advertised-socket
data and repair data on the control-source socket; after the fix both repair
data and HEARTBEAT_FRAG arrived on the advertised socket, with no wrong-port
packets. The test and packet parser are beside writer logic in
`src/dds/writer/fragment_repair_tests.zig`.

`fragment-routing-before.log`, `fragment-routing-after-debug.log` and
`fragment-routing-after-release.log` preserve the regression outcomes. The
complete safety checks passed 415 unit tests (1 skipped) and 210 integration
tests. All nine ordinary reliable engine pairings also passed
(`fragment-routing-validation.json` and logs).

The controlled loss comparison freezes the preceding count fix at `7ce98b4`
and copies its release executable with an unchanged SHA-256. Both variants
use the same protocol adapter, ReleaseFast library/adapter modes, UDP loopback,
CPUs 12/13 and the existing `drop_every_n=3` outgoing-packet hook. Every valid
case still requires complete payload verification, unique delivery and the
writer acknowledgment barrier. `fragment-routing-recovery.json` and all
logs retain the eight attempts, including failures.

| Reader | Payload / samples | Before routing fix | After routing fix |
| --- | --- | --- | --- |
| FastDDS 3.6.2 | 256 B / 1000 | Passed | Passed |
| CycloneDDS 0.10.5 | 256 B / 1000 | Passed | Passed |
| FastDDS 3.6.2 | 65536 B / 128 | ACK timeout | All 128 delivered, 43.9 ms to final reception |
| CycloneDDS 0.10.5 | 65536 B / 128 | Incomplete measurement | ACK timeout |

This fixes a real fragment routing defect and restores the FastDDS fragment
loss case. It does not close the CycloneDDS fragmented-loss gate; the checker
still returned nonzero, and no failed case has a valid performance metric.

The separate Cyclone diagnostic in `fragment-routing-cyclone.json`, logs and
`fragment-routing-cyclone.trace` used 16 samples. The sender reported an ACK
barrier while the application received only 6 samples. The first ordinary
user heartbeat arrived after DATA_FRAG, advertised `1..16`, and Cyclone's
trace then emitted ACKNACK base 17. CycloneDDS 0.10.5's
`q_receive.c` deliberately advances the initial gap to `lastSN + 1` on the
first heartbeat for volatile synchronization. The remaining fix therefore
needs to establish the new reader's initial sequence baseline before a
heartbeat advertises already-live data. The full traces and failed
comparisons remain evidence for that next independent change.

Diagnostics are optional: the ddsz adapter accepts a `debug_packets` value
after `drop_every_n`, and the Cyclone adapter can write finest tracing to
`DDSZ_BENCH_TRACE`. These default to disabled. The Cyclone trace goes to a
file so it cannot block the peer's result pipe.
