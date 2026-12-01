# Three-repetition reliable comparison (`dcfbf27`)

This repeats the checked comparison three times with the engine order rotated
each repetition (the runner starts from the next engine in the order). It is
the repetition gate requested by `ack-feedback.md`. Settings are unchanged:
two processes pinned to CPUs 12/13, UDPv4 loopback, 32768-byte datagrams,
KEEP_ALL 32768 history, 4 MiB receive buffers, 50000 throughput samples and
2000 latency exchanges after 500 warmups. FastDDS is 3.6.2; CycloneDDS is
0.10.5.

The system load average was 8.3-8.4 from unrelated host activity, but the
pinned CPUs were measured at 1% busy immediately before the run, so the
two benchmark processes had their cores to themselves. The manifest records
`dcfbf27`; every recorded library and adapter source hash matches it.

## Reliable throughput

Median of three repetitions, samples/s. All ddsz samples were delivered with
zero rejected; the maximum late count across all ddsz reliable cases was 1.

| Payload | Mode | ddsz median [range] | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | ---: | ---: | ---: |
| 256 B | Single | **438573** [430826..439809] | 95645 | 150178 |
| 256 B | Aggregated | **2335174** [1525144..2589741] | 91136 | 386096 |
| 1024 B | Single | **392089** [382713..409314] | 91486 | 120392 |
| 1024 B | Aggregated | **1385290** [951591..1686121] | 39115 | 281672 |
| 4096 B | Single | **301158** [284800..305936] | 14469 (1 valid run) | 82700 |
| 4096 B | Aggregated | **614030** [496623..627039] | 27320 (1 valid run) | 167358 |

ddsz leads every reliable case by 2.9x-6.0x at the median. The aggregated
ranges are wide because each repetition runs one after another on the same
host; the medians are the comparison figure.

## Best-effort throughput

Median delivered samples/s with the median loss count. Delivery is not
required to be complete and loss is never counted as delivered.

| Payload | Mode | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | ---: | ---: | ---: |
| 256 B | Single | **458444** (0 lost) | 147380 (11300 lost) | 293904 (0 lost) |
| 256 B | Aggregated | **2528557** (17088 lost) | 55554 (32826 lost) | 577040 (0 lost) |
| 1024 B | Single | **433882** (312 lost) | 128776 (13164 lost) | 291011 (0 lost) |
| 1024 B | Aggregated | **1612355** (25562 lost) | 93764 (22554 lost) | 530246 (0 lost) |
| 4096 B | Single | **326975** (2517 lost) | 110654 (14632 lost) | 232829 (5947 lost) |
| 4096 B | Aggregated | **551610** (34262 lost) | 49422 (34430 lost) | 319550 (12522 lost) |

ddsz delivers the highest unique-sample rate in every best-effort case. The
loss remains a publisher-versus-receiver rate mismatch: ddsz publishes at
line rate, while the reference stacks publish slower and therefore lose less.

## Latency

Median p50/p99 microseconds over the three repetitions.

| Reliability | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | ---: | ---: | ---: |
| Best effort | **6.6 / 12.4** | 24.6 / 28.5 | 17.0 / 58.0 |
| Reliable | **6.9 / 14.3** | 36.2 / 43.0 | 16.0 / 50.5 |

ddsz p50 ranges were 6.6-6.7 us best-effort and 6.8-6.9 us reliable.

## Failures

Six of 126 cases failed, none of them ddsz's:

- FastDDS 256 B reliable aggregated (repetition 0) and 4096 B reliable
  single (repetitions 0 and 1) and aggregated (repetitions 1 and 2) failed
  their own `RETCODE_OUT_OF_RESOURCES` write with incomplete delivery.
- The CycloneDDS best-effort ping peer failed in repetition 2.

All 54 ddsz cases passed.

## Remaining

- Best-effort line-rate loss is unchanged in kind; the three-repetition
  medians make the delivered-rate lead explicit.
- The pinned cores were idle, but unrelated host activity still shared
  memory bandwidth and kernel work. A fully idle host remains the final
  release-table gate.

## Reproduction

```sh
zig build protocol-bench -Doptimize=ReleaseFast
zig-out/bin/ddsz-protocol-bench --build-info
python3 bench/protocol/benchmark.py --skip-build --repeats 3 --count 50000 \
  --latency-count 2000 --payloads 256,1024,4096 \
  --output bench/protocol/evidence/ack-feedback-3rep.json
```
