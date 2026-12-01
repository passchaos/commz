# Checked UDP comparison at `827c9ab`

This is a one-repetition re-run of the checked protocol comparison after the
receive-path batching, reliable clock-read and reactor-spin changes. It uses
the same harness as `release-comparison.md`: two processes pinned to CPUs
12/13, UDPv4 loopback, 32768-byte datagram budget, 32768-sample KEEP_ALL
history, 50000 throughput samples and 2000 latency exchanges after 500
warmups. The ddsz adapter and the imported DDS library both report
ReleaseFast with Zig 0.16.0. FastDDS is 3.6.2 at
`39303846fb8534ef69fa65f9fa4bcc9e6a7c995a`; CycloneDDS is the installed
0.10.5 in `/opt/ros/humble`.

The run was taken on the shared host under load average ~7.5, with one
repetition instead of the three used by `release-comparison.md`. Absolute
numbers are therefore not directly comparable with that idle-host table; the
same-session engine comparison is. `head-comparison.json` records every run
and the source/binary fingerprints; `head-comparison.logs/` holds every peer
log.

## Results

Reliable throughput, samples/s, all 50000 samples delivered with zero wrong
payloads:

| Payload | Mode | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | ---: | ---: | ---: |
| 256 B | Single | **443016** | 94215 | 158357 |
| 256 B | Aggregated | 223069 | 75634 | **439389** |
| 1024 B | Single | **417881** | 90364 | 126585 |
| 1024 B | Aggregated | 70847 | 28480 | **349286** |
| 4096 B | Single | **293195** | 85452 | 79430 |
| 4096 B | Aggregated | 64304 | Failed | **139187** |

Best-effort throughput (delivery is not required to be complete):

| Payload | Mode | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | ---: | ---: | ---: |
| 256 B | Single | **428991** (0 lost) | 144840 (10480 lost) | 282370 (0 lost) |
| 256 B | Aggregated | **3557017** (15472 lost) | 93488 (20386 lost) | 601127 (0 lost) |
| 1024 B | Single | **448624** (2247 lost) | 131756 (12545 lost) | 289494 (0 lost) |
| 1024 B | Aggregated | **1722013** (27292 lost) | 89298 (24085 lost) | 545412 (0 lost) |
| 4096 B | Single | **355368** (1949 lost) | 111737 (15092 lost) | 226631 (5946 lost) |
| 4096 B | Aggregated | **778972** (29390 lost) | 29911 (40368 lost) | 322607 (12622 lost) |

Pinned background-thread ping-pong, p50/p99 round-trip microseconds:

| Reliability | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | ---: | ---: | ---: |
| Best effort | **7.7 / 12.6** | 24.5 / 27.8 | 16.6 / 236.1 |
| Reliable | **7.7 / 15.2** | 36.5 / 41.9 | 16.2 / 45.7 |

## What changed since `f7623da`

The earlier checked run recorded 419.8/620.5 us best-effort/reliable p50 and
18101 reliable 256 B single-mode samples/s. Those gaps are gone at this
revision: the pinned ping-pong is 7.7 us and reliable single-mode throughput
is 443k samples/s at 256 B.

The last fix in this series was the reactor idle spin. With
`app_thread_data_poll` enabled, an application that drains its queue instead
of polling the socket lets the 1 ms application lease expire; the reactor
then spun for `spin_us` per loop and competed with the drain loop for the
pinned core. The aggregated 256 B reliable case consequently rejected 1963
samples and failed with `IncompleteReliableDelivery`. The reactor now skips
the idle spin whenever `app_thread_data_poll` is enabled; its control step
still drains user sockets once when the application stops. The same case now
delivers all 50000 samples with zero rejected, and the run has one failure
instead of four.

## Remaining gaps

- Aggregated reliable throughput is below CycloneDDS at every payload
  (223k/71k/64k versus 439k/349k/139k). Every ddsz sample is delivered, but
  the repair path reports late retransmissions (3, 85 and 255 samples), which
  extends the publisher-start-to-final-reception interval. This is the next
  reliable-path target.
- Best-effort aggregated publishing reaches 0.78-3.56M samples/s but loses
  samples at the receiver; CycloneDDS publishes slower and loses none. The
  harness reports loss explicitly and does not count it as delivered.
- FastDDS fails the 4096 B reliable aggregated case with
  `RETCODE_OUT_OF_RESOURCES`; the log is retained. The failure is FastDDS's,
  not ddsz's.
- The run has one repetition on a loaded host. Three repetitions on an idle
  host are still needed before using these ratios in the release comparison
  tables.

## Reproduction

```sh
zig build protocol-bench -Doptimize=ReleaseFast
zig-out/bin/ddsz-protocol-bench --build-info
python3 bench/protocol/benchmark.py --skip-build --repeats 1 --count 50000 \
  --latency-count 2000 --payloads 256,1024,4096 \
  --output bench/protocol/evidence/head-comparison.json
```
