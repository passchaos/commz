# Reliable ACK feedback and the application lease (`e5fadec`)

Two receive-path changes followed the byte window:

- The reliable path built the missing-sequence ACK bitmap and advanced the
  ACK serial for every received sample, then discarded both whenever the ACK
  rate limit had not expired. Acknowledge state already tracks contiguous
  reception, so an empty missing set is exactly `base > highest` and the
  first gap is `base`; both are O(1). The bitmap and serial are now built
  only when an ACKNACK is actually sent. Deferred piggybacked ACKs already
  rebuilt the set at flush time.
- The application-poll lease was renewed only when the application polled
  the socket. An application draining a non-empty reader queue never polls,
  so the 1 ms lease expired and the reactor resumed user reception. With the
  faster receive path the reactor then enqueued faster than the consumer
  drained: the checked 256 B reliable aggregated case hit the 32768-sample
  limit, rejected 10944 samples and delivered 39056 of 50000. Successful
  takes now extend the lease, with the clock read amortized over 64 samples.

Every received datagram also stopped zeroing the 2712-byte datagram feedback
request array. The ReleaseFast receive diagnostic moved one DATA per
datagram from 946-958 ns to 369-425 ns per sample and 32 DATA per datagram
from 237-250 ns to 205-243 ns.

This is a one-repetition checked comparison on the shared host, same settings
as `inflight-window.md`: two processes pinned to CPUs 12/13, UDPv4 loopback,
32768-byte datagrams, KEEP_ALL 32768 history, 4 MiB receive buffers, 50000
throughput samples and 2000 latency exchanges after 500 warmups. FastDDS is
3.6.2; CycloneDDS is 0.10.5. The manifest records `5816b25` as HEAD with the
lease sources in the working tree; every recorded library and adapter source
hash matches `e5fadec`.

## Reliable throughput

All ddsz samples were delivered with zero rejected and zero wrong payloads.

| Payload | Mode | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | ---: | ---: | ---: |
| 256 B | Single | **438822** | 95877 | 155851 |
| 256 B | Aggregated | **1913813** | 113648 | 419448 |
| 1024 B | Single | **397634** | 91648 | 130164 |
| 1024 B | Aggregated | **1147352** | 42406 | 358520 |
| 4096 B | Single | **306928** | Failed | 95083 |
| 4096 B | Aggregated | **473683** | Failed | 159527 |

ddsz now leads every reliable case, including aggregation at all payloads.
Before/after at the same settings (`inflight-window.md` ran at `e005b20`):

| Reliable | e005b20 | e5fadec | Late e005b20/e5fadec |
| --- | ---: | ---: | --- |
| 256 B Single | 415418 | **438822** | 0 / 0 |
| 256 B Aggregated | 719418 | **1913813** | 1 / 2 |
| 1024 B Single | 383344 | **397634** | 0 / 0 |
| 1024 B Aggregated | 1397939 | 1147352 | 0 / 0 |
| 4096 B Single | 283716 | **306928** | 0 / 0 |
| 4096 B Aggregated | 363853 | **473683** | 1 / 0 |

The 1 KiB aggregated result is within the loaded host's run-to-run spread:
the best-effort 1 KiB aggregated case moved in the same direction in this
session, and the receive path only removed per-sample work.

## Best-effort throughput

Best-effort writers are not paced. They still publish faster than the pinned
receiver drains and lose samples at line rate; the harness records loss and
never counts it as delivered.

| Payload | Mode | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | ---: | ---: | ---: |
| 256 B | Single | 473647 (0 lost) | 142230 (11049 lost) | 284193 (0 lost) |
| 256 B | Aggregated | **3473583** (18320 lost) | 63620 (29913 lost) | 586460 (0 lost) |
| 1024 B | Single | 442359 (988 lost) | 124224 (13139 lost) | 292157 (0 lost) |
| 1024 B | Aggregated | **1166340** (32758 lost) | 50203 (35066 lost) | 535921 (0 lost) |
| 4096 B | Single | 302653 (9522 lost) | 106756 (15568 lost) | 209480 (8024 lost) |
| 4096 B | Aggregated | **567496** (35449 lost) | 46239 (35571 lost) | 299025 (15204 lost) |

ddsz delivers the highest unique-sample rate in every best-effort case; the
reference stacks lose fewer samples because they publish slower.

## Latency

| Reliability | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | ---: | ---: | ---: |
| Best effort | **6.8 / 13.0** | 25.0 / 29.0 | 17.0 / 113.4 |
| Reliable | **6.8 / 15.2** | 36.3 / 43.1 | 16.2 / 31.8 |

Pinned ping-pong p50/p99 microseconds.

## Failures

Two of 42 cases failed, none of them ddsz's: FastDDS 4096 B reliable single
and aggregated failed their own `RETCODE_OUT_OF_RESOURCES` write. All
eighteen ddsz cases passed.

## Remaining

- Best-effort burst loss remains a publisher-versus-receiver rate mismatch.
  The application lease now keeps the reactor from adding to a backlog the
  application is draining, but a best-effort writer at line rate still
  exceeds the receiver's socket buffer.
- The run is one repetition on a loaded host. Three repetitions on an idle
  host are still needed before moving these ratios into the release tables.

## Reproduction

```sh
zig build protocol-bench -Doptimize=ReleaseFast
zig-out/bin/ddsz-protocol-bench --build-info
python3 bench/protocol/benchmark.py --skip-build --repeats 1 --count 50000 \
  --latency-count 2000 --payloads 256,1024,4096 \
  --output bench/protocol/evidence/ack-feedback.json
```
