# Receive-path revalidation (`c112114`)

The ACK-feedback, feedback-batch and application-lease changes were rechecked
against the fan-out, multi-writer and discovery-scaling probes after the
three-repetition comparison. The host load average was about 8 from unrelated
activity, so absolute times are compared with the original idle-host baselines
in `receive-throughput.md` and `multiwriter.md`; the same-engine lead and the
complete-delivery gates are the regression signal.

## One writer, four readers

`fanout_probe.py`: two rounds of 2000 reliable batched 256-byte samples, four
subscribers on distinct participant indices sharing CPU 13, one writer on
CPU 12 that waits for all four matches.

| 1 writer, 4 readers | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Delivery median | **8.5 ms** | 97.9 ms | 66.7 ms |
| Delivery range | 3.8-11.5 ms | 36.2-161.0 ms | 59.1-75.7 ms |
| Samples lost | 0 | 0 | 0 |

All eight subscriber runs per engine reported and delivered every sample.
The previous idle-host baseline was 6.6 ms / 54.2 ms / 87.1 ms; the relative
lead is preserved (about 7.8x CycloneDDS and 11.5x FastDDS here).

## Several writers into one reader

`multiwriter_cross_probe.py`: two rounds per writer count, 4000 reliable
batched 256-byte samples with a shared start barrier, every attempt delivered
all samples with no loss.

| Writers | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| 2 | **3.86 ms** | 22.19 ms | 11.32 ms |
| 4 | **4.94 ms** | 20.47 ms | 13.76 ms |

The idle-host baseline was 2.63 / 21.44 / 9.97 ms at two writers and
3.48 / 21.31 / 8.72 ms at four; ddsz remains 2.9-5.7x faster.

## Discovery scaling with nine subscribers

`scaling_probe.py`: three rounds; nine subscribers start first and one writer
waits for all nine matches. Times include process start.

| 1 writer, 9 readers | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Last subscriber ready, median [range] | **12.3 ms** [10.8-14.4] | 220.9 ms [218.6-230.9] | 49.1 ms [42.0-49.2] |
| Writer sees all nine, median [range] | **13.8 ms** [12.4-15.8] | 241.0 ms [239.1-250.7] | 52.8 ms [45.7-53.0] |

The idle-host baseline was 8.4-12.0 ms / 9.8-13.7 ms for ddsz, 39.8-46.7 /
43.6-50.6 ms for CycloneDDS and 215.1-233.8 / 235.5-254.6 ms for FastDDS.
ddsz still scales about 4x better than CycloneDDS and 17x better than
FastDDS at nine subscribers.

## Fragmented 64 KiB ping-pong

`fragment_ping_probe.py`: two rounds of 200 measured round trips with
65536-byte payloads, which each side splits into three DATA_FRAG datagrams
and reassembles. This was the one documented ddsz deficit: the earlier
evidence recorded 89.9-92.7 us reliable p50, worse than FastDDS 77.1-78.2
and CycloneDDS 54.6-55.2. It no longer reproduces.

| 64 KiB ping p50/p99 | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Best effort | **39.2 / 50-58 us** | 62.3 / 2486-3088 us | 49.7 / 748-982 us |
| Reliable | **42.5 / 71-110 us** | 76.7 / 2451-3207 us | 54.1 / 3976-4013 us |

The reliable penalty over best-effort is now 3.3 us instead of roughly 47 us.
The lazy ACK bitmap/serial work removed the per-fragment feedback cost that
dominated this path; ddsz now leads both fragmented modes and both p50 and
p99. The original observation and its explanation remain in
`receive-throughput.md` as history.

## Fragmented 64 KiB throughput

The checked harness with `--payloads 65536 --count 1000 --repeats 2` (three
DATA_FRAG datagrams per sample). All 36 attempts passed and every reliable
attempt delivered all 1000 samples with zero loss.

| 64 KiB workload | ddsz | FastDDS 3.6.2 | CycloneDDS 0.10.5 |
| --- | --- | --- | --- |
| Reliable unbatched | **31751/s** | 330/s | 11072/s |
| Reliable batch-32 | **31769/s** | 15401/s | 12408/s |
| Best-effort unbatched | 37626/s, 540-675 lost | 29825/s, 296-326 lost | 10926/s, 694-723 lost |
| Best-effort batch-32 | 27405/s, 361-610 lost | 17743/s, 4-28 lost | 13881/s, 681-771 lost |

The earlier 4 MiB-buffer table recorded ddsz reliable unbatched at 14.5k/s
and batch-32 at 13.4k/s, with FastDDS 7% ahead in the batched case. The lazy
ACK work more than doubled ddsz's reliable fragmented throughput, so the
batched deficit is now a 2.1x lead and the unbatched mode is 2.9x CycloneDDS.
FastDDS's reliable unbatched path collapsed to 330/s in this run; the harness
still delivered all samples, so it is recorded rather than treated as a
failure. Best-effort fragmented bursts still exceed the receiver ceiling for
every synchronous publisher; ddsz delivers the highest rate but loses more
samples than FastDDS's self-pacing asynchronous publish.

## Raw data

- `fanout-revalidation.json`
- `multiwriter-revalidation.json`
- `scaling-revalidation.json`
- `fragment-ping-revalidation.json`
- `fragment-throughput-revalidation.json`

## Reproduction

```sh
zig build protocol-bench -Doptimize=ReleaseFast
python3 bench/protocol/evidence/fanout_probe.py
python3 bench/protocol/evidence/multiwriter_cross_probe.py
python3 bench/protocol/evidence/scaling_probe.py
python3 bench/protocol/evidence/fragment_ping_probe.py
```
