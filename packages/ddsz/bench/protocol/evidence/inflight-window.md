# Unacknowledged-byte pacing (`e005b20`)

A reliable writer used to keep its whole history in flight: with KEEP_ALL
32768 samples and 4 KiB payloads that is 128 MiB, far beyond the peer's
socket buffer. The receiver dropped the excess, and the reliable repair path
re-transmitted it, producing a repair storm. The checked 4 KiB aggregated
case at `827c9ab` took 0.78 s, reported 255 late samples and received 35257
datagrams for 50000 samples.

`Config.max_inflight_bytes` (default: `receive_buffer_bytes`) now bounds the
unacknowledged payload bytes a reliable writer may hold. The writer counts
appended, trimmed, acknowledged and lifespan-pruned payload bytes; a write
blocks while the window is full. The window only applies when a reliable
reader is matched and the incoming batch fits inside it, so oversized batches
and writers without a reliable reader keep the resource-limit behavior.

This is a one-repetition checked comparison on the shared host, same settings
as `head-comparison.md`: two processes pinned to CPUs 12/13, UDPv4 loopback,
32768-byte datagrams, KEEP_ALL 32768 history, 4 MiB receive buffers, 50000
throughput samples and 2000 latency exchanges after 500 warmups. FastDDS is
3.6.2; CycloneDDS is 0.10.5.

The run's manifest records `87c70c2` as HEAD with the window sources in the
working tree. The only difference from the committed `e005b20` is the
oversized-batch guard: a batch larger than the window bypasses pacing. The
largest batch here is 32x4120 bytes, far below the 4 MiB window, so the guard
is not exercised and the measurements apply to `e005b20` for these workloads.

## Reliable throughput

All ddsz samples were delivered with zero rejected and zero wrong payloads.

| Payload | Mode | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | ---: | ---: | ---: |
| 256 B | Single | **415418** | 96875 | 155084 |
| 256 B | Aggregated | **719418** | 112024 | 437793 |
| 1024 B | Single | **383344** | 92277 | 123998 |
| 1024 B | Aggregated | **1397939** | Failed | 306669 |
| 4096 B | Single | **283716** | Failed | 83633 |
| 4096 B | Aggregated | **363853** | 17437 | 174913 |

Before/after the window at the same 4 MiB buffer setting (`head-comparison`
ran at `827c9ab`):

| Aggregated reliable | Before | After | Late before/after |
| --- | ---: | ---: | --- |
| 256 B | 223069 | **719418** | 3 / 1 |
| 1024 B | 70847 | **1397939** | 85 / 0 |
| 4096 B | 64304 | **363853** | 255 / 1 |

The earlier 1 KiB/4 KiB tails were repair-driven, not publisher-limited: the
publisher's write loop had already finished while the receiver was still
asking for dropped samples. Pacing removes the drop and therefore the tail.

## Best-effort throughput

Best-effort writers are not paced (the window is a reliable-writer policy).
They still publish faster than the pinned receiver drains and lose samples at
line rate; the harness records loss and never counts it as delivered.

| Payload | Mode | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | ---: | ---: | ---: |
| 256 B | Single | 468801 (0 lost) | 144822 (10388 lost) | 292927 (0 lost) |
| 256 B | Aggregated | **2309984** (25424 lost) | 96445 (21260 lost) | 600395 (0 lost) |
| 1024 B | Single | 446050 (0 lost) | 129722 (12556 lost) | 279355 (0 lost) |
| 1024 B | Aggregated | **1403327** (29176 lost) | 53379 (34168 lost) | 544479 (0 lost) |
| 4096 B | Single | 268771 (20268 lost) | 112061 (14690 lost) | 224052 (6737 lost) |
| 4096 B | Aggregated | **763169** (30004 lost) | 53801 (33106 lost) | 320579 (13105 lost) |

## Latency

| Reliability | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | ---: | ---: | ---: |
| Best effort | **7.8 / 12.8** | 24.9 / 28.8 | Failed |
| Reliable | **8.1 / 17.4** | 35.8 / 41.9 | 16.1 / 49.8 |

Pinned ping-pong p50/p99 microseconds; the window does not affect the
one-sample round trip. The CycloneDDS best-effort ping peer failed in this
run; `head-comparison.md` recorded 16.6/236.1 us for it at `827c9ab`.

## Failures

Three of 42 cases failed, none of them ddsz's:

- FastDDS 1024 B reliable aggregated and 4096 B reliable single failed their
  own `RETCODE_OUT_OF_RESOURCES` write.
- The CycloneDDS best-effort ping peer failed.

All eighteen ddsz cases passed.

## Remaining

- Best-effort burst loss remains a publisher-versus-receiver rate mismatch;
  the reference stacks publish slower and therefore lose less. It is not a
  reliable-delivery claim.
- The run is one repetition on a loaded host. Three repetitions on an idle
  host are still needed before moving these ratios into the release tables.
- The byte window defaults to the local receive buffer, which is a proxy for
  the peer's buffering. `Config.max_inflight_bytes` tunes it for asymmetric
  deployments.

## Reproduction

```sh
zig build protocol-bench -Doptimize=ReleaseFast
zig-out/bin/ddsz-protocol-bench --build-info
python3 bench/protocol/benchmark.py --skip-build --repeats 1 --count 50000 \
  --latency-count 2000 --payloads 256,1024,4096 \
  --output bench/protocol/evidence/inflight-window.json
```
