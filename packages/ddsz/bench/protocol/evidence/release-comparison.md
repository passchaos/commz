# Checked ReleaseFast UDP comparison

The DDS library at `f7623da` and the benchmark adapter both report
ReleaseFast with Zig 0.16.0. The benchmark build and failure-reporting patch
is identified by the source/build/executable SHA-256 fingerprints in
`release-comparison.json`. Dynamic reference libraries are fingerprinted as
resolved by `ldd`. FastDDS is 3.6.2 at
`39303846fb8534ef69fa65f9fa4bcc9e6a7c995a`; CycloneDDS is the installed
0.10.5 library and IDL compiler in `/opt/ros/humble`.

Three repetitions rotate engine order. Every case uses two processes pinned
to CPUs 12/13 with performance governors, UDPv4 loopback, a 32768-byte
datagram budget and 32768-sample KEEP_ALL history. Payload sizes are 256,
1024 and 4096 bytes; throughput attempts publish 50000 samples, latency
attempts perform 2000 exchanges after 500 warmups. Aggregation and codec
differences are described in `../README.md`. No compiler or test processes
were running during measurement.

All 126 planned attempts completed. There are 116 valid results and 10
failures, and the runner exited with status 1. Failed attempts have no valid
performance metric: they remain in `failures` with their peer logs and are
not treated as successful delivery or silently retried.

The table shows median reliable delivery rate in samples/s for successful
attempts and the number of successful attempts out of three. Every successful
reliable throughput attempt delivered all 50000 samples with zero invalid
payloads or duplicates. ddsz and CycloneDDS each completed all 18 reliable
throughput attempts, validating 900000 samples per engine.

| Payload | Mode | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | ---: | ---: | ---: |
| 256 B | Single | 18101 (3/3) | 93191 (3/3) | 151831 (3/3) |
| 256 B | Aggregated | 15880 (3/3) | 13636 (3/3) | 395322 (3/3) |
| 1024 B | Single | 93037 (3/3) | 91645 (3/3) | 121898 (3/3) |
| 1024 B | Aggregated | 23856 (3/3) | 37714 (2/3) | 290498 (3/3) |
| 4096 B | Single | 10460 (3/3) | 14728 (1/3) | 87233 (3/3) |
| 4096 B | Aggregated | 10908 (3/3) | Failed (0/3) | 169574 (3/3) |

Variability matters: ddsz's reliable 256-byte single case ranged from 11238
to 327074 samples/s. Its aggregated cases remained slow after the rank
optimization. These results do not establish a general throughput lead.

The latency table shows the median of successful runs' p50 round-trip
latencies in microseconds, with successful-attempt counts. It measures busy
`take` polling with all background threads sharing their process's pinned
CPU; it does not measure foreground `step` or application-thread data polling.

| Reliability | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | ---: | ---: | ---: |
| Best effort | 419.8 (2/3) | 24.6 (3/3) | 16.8 (2/3) |
| Reliable | 620.5 (3/3) | 36.1 (3/3) | 16.2 (3/3) |

The failures are retained explicitly:

- ddsz: one best-effort 4096-byte single throughput attempt ended without a
  complete measurement; one best-effort ping-pong attempt timed out waiting
  for a reply, while the pong peer reported all 2500 received requests.
- FastDDS: seven write failures returned `RETCODE_OUT_OF_RESOURCES` (5):
  five reliable 4096-byte attempts, one reliable aggregated 1024-byte attempt
  and one best-effort aggregated 256-byte attempt. These are failures under
  this history/topology configuration; the logs do not establish their cause.
- CycloneDDS: one best-effort ping-pong attempt timed out.

Best-effort throughput never implies complete delivery. For ddsz's 256-byte
single case the three lost-sample counts were 629, 5574 and 0; aggregation
lost 23376, 31552 and 30048 of 50000 samples. Raw results preserve all loss,
reordering, submission-time and reception-time values for every valid run.

The preceding `release-first-attempt.json` and logs preserve 31 valid results
before the old fail-fast runner stopped at a FastDDS 4096-byte write failure.
That partial attempt is not included in the tables. `release-validation.json`
records all nine publisher/subscriber engine pairings passing reliable
1000-sample throughput and 50-exchange ping-pong plus warmups. That validation
ran while test compilation was active and is correctness evidence only.
`zig build test-all -Doptimize=ReleaseFast` passed 404 unit tests (1 skipped)
and 210 integration tests.

Reproduce the complete comparison:

```sh
zig build protocol-bench -Doptimize=ReleaseFast
zig-out/bin/ddsz-protocol-bench --build-info
python3 bench/protocol/benchmark.py --repeats 3 --count 50000 \
  --latency-count 2000 --payloads 256,1024,4096 \
  --output /tmp/release-comparison.json
```

The next receive-path candidates are the repeated arena compaction when
large live queues exceed 16 MiB, negative-ACK emission while a repair batch
advances the gap base, and the pinned background-thread handoff. These need
separate measurements and correctness verification before attributing gains.
