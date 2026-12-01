# ddsz vs RustDDS checked comparison

RustDDS is the most widely used pure-Rust DDS implementation (Atostek Oy,
`rustdds` 0.14.3). This note compares it with ddsz using the same checked
two-process UDP harness that produces the FastDDS and CycloneDDS numbers.

## Methodology

- RustDDS 0.14.3 at commit `b790720b` (local checkout
  `/nav_env/Work/rustdds`). The adapter is `bench/protocol/rustdds`: it mirrors
  the ddsz adapter's frame (`uint64 seq, uint64 sent_ns,
  sequence<octet> payload`), topics (`protocol/data`, `protocol/ping`,
  `protocol/pong`), type name (`protocol::Frame`), end markers and JSON
  accounting. It uses RustDDS's native typed path: serde CDR little-endian
  serialization, `KEEP_ALL` history with `max_samples = 32768`, a 4 MiB socket
  receive buffer, `take(1024)` batches for throughput roles and per-sample
  `take_next_sample` with a spin for ping/pong.
- `rustdds_probe.py` drives both engines through `benchmark.py`'s `run_pair`,
  so timeouts, required delivery counts, payload validation, the reliable
  acknowledgment barrier and the failure accounting are identical to the
  FastDDS/Cyclone comparison. Two repetitions with rotated engine order, 50000
  throughput samples, 2000 latency exchanges after 500 warmups, CPUs 12/13,
  UDP loopback.
- Each engine is paired with itself. The two adapters are not paired with each
  other because RustDDS's serde adapter emits CDR little-endian while the ddsz
  benchmark frame uses the XCDR2 encapsulation; cross-engine payload decoding
  is therefore not part of this comparison.

## Throughput

Medians of the two valid repetitions, samples/s; the loss column is the
receiver's reported loss (best-effort is not required to be complete).

| Payload | Mode | ddsz | RustDDS 0.14.3 |
| --- | --- | ---: | ---: |
| 256 B | Best-effort single | **464372** (0 lost) | 305636 (10713-15207 lost) |
| 256 B | Best-effort batch-32 | **2233277** (19536-27424 lost) | 302763 (12734-14379 lost) |
| 1 KiB | Best-effort single | **423647** (420-1842 lost) | 208920 (3593-3930 lost) |
| 1 KiB | Best-effort batch-32 | **1156887** (27962-34582 lost) | 195526 (4404-8288 lost) |
| 4 KiB | Best-effort single | **329037** (1570-6831 lost) | Failed (incomplete) |
| 4 KiB | Best-effort batch-32 | **483214** (34302-40191 lost) | Failed (incomplete) |
| 256 B | Reliable single | **439709**, 50000/50000 | Failed (reliable loss) |
| 256 B | Reliable batch-32 | **2569023**, 50000/50000 | Failed (reliable loss) |
| 1 KiB | Reliable single | **398427**, 50000/50000 | Failed (reliable loss) |
| 1 KiB | Reliable batch-32 | **1338087**, 50000/50000 | Failed (reliable loss) |
| 4 KiB | Reliable single | **294323**, 50000/50000 | Failed (peer failure) |
| 4 KiB | Reliable batch-32 | **433878**, 50000/50000 | Failed (peer failure) |

All 28 ddsz runs completed; every reliable ddsz run delivered all 50000
samples with zero loss. RustDDS completed the four best-effort 256 B/1 KiB
cases and failed every reliable case and both 4 KiB best-effort cases.

The 256 B reliable failure is representative. The RustDDS publisher wrote
50000 samples in 264.6 ms and `wait_for_acknowledgments` reported success, but
the subscriber took only 34021 unique samples (15979 lost) after 2.47 s:
RustDDS's `KEEP_ALL` reader cache (32768 samples) overflowed under the burst
and dropped samples that had already been acknowledged at the RTPS level. A
diagnostic with the reader/writer resource limit raised to 65536 delivered all
50000 samples, but took 13.0 s (about 3.8k samples/s), still about 116x behind
ddsz's 439.7k single-mode median. The 4 KiB best-effort failures are incomplete
measurements: the subscriber received 44253/50000 samples and never saw an end
marker because the 10 end markers were sent while its receive backlog was
still full.

## Latency

Pinned 256-byte ping-pong, p50/p99 microseconds, median of two runs:

| Reliability | ddsz | RustDDS 0.14.3 |
| --- | ---: | ---: |
| Best effort | **6.8 / 7.7-14.1** | 35.4 / 45.4-52.0 |
| Reliable | **6.7 / 14.3** | 52.9 / 3167.8-3211.7 |

ddsz is 5.2x faster at the best-effort p50 and 7.9x at the reliable p50.
RustDDS's reliable p99 is about 3.2 ms against ddsz's 14.3 us; its reader
event-loop handoff and reliable cache handling dominate the tail.

## Functional comparison

RustDDS's own README feature status versus ddsz's implemented-and-tested
matrix (see the ddsz README for the full list and interop evidence):

| Area | ddsz | RustDDS 0.14.3 |
| --- | --- | --- |
| RTPS/DDS over UDP | yes | yes |
| Reliable + best-effort, history, resource limits | yes | yes |
| Keyed and unkeyed topics | yes | yes |
| Sample fragmentation / large payloads | yes, cross-vendor verified | yes |
| `wait_for_acknowledgments` | yes | yes |
| Async/futures API | no (sync + threads) | yes (native async API) |
| Zero-copy receive | yes (`takeLoan`) | yes (README) |
| ROS 2 message/CLI/service interop | yes (both Humble RMWs) | yes (ROS 2 is the primary target; `ros2-client`) |
| DDS-Security | built-in, cross-vendor interop verified | optional `security` feature (OpenSSL) |
| XTypes / TypeObjects / IDL compiler | yes, full IDL compiler and assignability | partial TypeInformation; no IDL compiler |
| Content-filtered topics | yes, FastDDS interop verified | no ContentFilteredTopic entity (advertises the discovery property only) |
| MultiTopic | yes | no |
| Partition QoS | yes | no (commented out in the source) |
| Time-based filter, deadline, latency budget | yes | no (not checked in the README status list) |
| Presentation / coherent sets | yes | no (README status list) |
| Ownership EXCLUSIVE per-instance filtering | yes | matching only (README) |
| Discovery Server (CLIENT/SERVER/SUPER_CLIENT) | yes, FastDDS interop | no |
| TCP / TLS transport | yes | no (UDP only) |
| Persistence | per-writer log | no |
| DDS-RPC | yes (ROS 2 services) | through `ros2-client`, not the core crate |

RustDDS's strengths are its pure-Rust async API, the `ros2-client` ecosystem,
zero-copy receive and an optional DDS-Security implementation. On the protocol
surface measured here, ddsz covers the broader QoS, type-system, discovery and
transport feature set.

## Reproduction

```sh
zig build protocol-bench -Doptimize=ReleaseFast
cd bench/protocol/rustdds && CARGO_TARGET_DIR=/tmp/ddsz-rustdds-target cargo build --release
python3 bench/protocol/evidence/rustdds_probe.py
```

The probe rebuilds the Rust adapter when the binary is missing. The RustDDS
dependency is a local path (`/nav_env/Work/rustdds`) so the recorded commit
identifies the exact library revision.

## Conclusion

On the checked UDP workload ddsz is 1.5x-8x faster in best-effort delivered
throughput, 5x-8x lower in latency, and completes every reliable 50k-sample
case that RustDDS fails at 256 B, 1 KiB and 4 KiB. RustDDS remains a mature
pure-Rust DDS for ROS 2 with a strong async API, but it does not match ddsz's
burst reliability, flow control or raw protocol performance.
