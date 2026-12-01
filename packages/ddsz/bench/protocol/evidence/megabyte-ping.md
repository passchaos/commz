# 1 MiB payload ping

The 64 KiB ping covers three-fragment samples. This checkpoint pushes the
payload to 1 MiB (1048000 bytes plus the 24-byte frame), which becomes 34
DATA_FRAG datagrams at the 31000-byte fragment size, and measures the same
ping-pong across all three engines.

## Results

300 recorded round trips per run, three runs per engine, reliable KEEP_ALL and
best-effort, UDP loopback with an equal 8 MiB receive buffer. Full data in
megabyte-ping.json:

Current run at `2201d7d` (the baseline below is retained as history):

| Mode | Engine | p50 | p99 | Peak RSS (rx / tx) |
| --- | --- | --- | --- | --- |
| Reliable | ddsz | 834-839 us | **3.37-4.16 ms** | 8.6-9.7 / 9.5-10.6 MB |
| Reliable | FastDDS 3.6.2 | 1495-1691 us | 6.12-6.59 ms | 1103.6 MB |
| Reliable | CycloneDDS 0.10.5 | 7988-7992 us | 12.1-12.3 ms | 16.4 MB |
| Best-effort | ddsz | 739-750 us | 0.79-1.09 ms | 7.4-7.6 MB |
| Best-effort | FastDDS 3.6.2 | 1446-1464 us | 5.87-6.44 ms | 1102.1 MB |
| Best-effort | CycloneDDS 0.10.5 | 1159-1209 us | 6.76-7.37 ms | 13.5 MB (one run timed out) |

The earlier recorded baseline, from before the take-renewed application lease:

| Mode | Engine | p50 | p99 | Peak RSS (rx / tx) |
| --- | --- | --- | --- | --- |
| Reliable | ddsz | 805-818 us | 12.1-12.2 ms | 9.5-13.0 / 9.6-12.1 MB |
| Reliable | FastDDS 3.6.2 | 1504-1700 us | 5.95-6.82 ms | 1103.6 MB |
| Reliable | CycloneDDS 0.10.5 | 7989-7996 us | 12.1-15.6 ms | 14.4-16.5 MB |
| Best-effort | ddsz | 733-736 us | 0.75-0.78 ms (one 4.4 ms) | 7.4 MB |
| Best-effort | FastDDS 3.6.2 | 1444-1469 us | 5.88-7.17 ms | 1102.1 MB |
| Best-effort | CycloneDDS 0.10.5 | 1181-1226 us | 6.71-7.21 ms | 13.4 MB |

ddsz leads the 1 MiB p50 by 1.8x over FastDDS and 9.6x over CycloneDDS in
reliable mode, and by 1.9x / 1.6x in best-effort mode; the reliable p99 is
also the best of the three. The RSS gap is the acknowledged-payload release:
ddsz keeps about 9-11 MB live for the whole run while FastDDS holds about
1.1 GB and Cyclone about 16 MB.

## The reliable tail is a receive handoff, not the protocol path

ddsz's best-effort 1 MiB p99 is about 0.75 ms, but the reliable p99 is 12 ms
even though every run is loss-free and the probe validates sequence and
payload (`wrong: 0`). Isolating the receive mode explains it:

| ddsz reliable 1 MiB, 300 samples | p50 | p99 | samples > 2 ms |
| --- | --- | --- | --- |
| Default application poll + reactor, one core per process | 0.97-1.01 ms | 5.7-12.2 ms | 11% |
| Reactor stopped after matching (`DDSZ_BENCH_SOLO=1`) | 0.94 ms | 1.20 ms | 0 |
| Two cores per process (ping 0,1 / pong 2,3) | 0.80-0.82 ms | 0.86-0.87 ms | 0 |

With the reactor stopped the tail disappears, and giving each process two
cores reproduces the same clean p99 (0.86-0.87 ms) while keeping the reactor
running. The tail is therefore single-core CFS contention between the
application and reactor threads, not the DDS receive path: a 1 MiB sample
takes 34 fragments, and when both threads share one core the app is
occasionally descheduled while the reactor runs. Latency-critical large-payload
deployments should give the participant at least two cores; with one core the
default application-poll mode is still the best of the tested receive modes.
Reactor-only reception (`DDSZ_BENCH_APP_POLL=0`) is worse: many 3-32 ms stalls.

## Tail improvement at the current revision

The take-renewed application lease (`e5fadec`) targets exactly this handoff:
successful takes extend the lease, so while the application is draining a
34-fragment sample the reactor keeps yielding the user sockets instead of
resuming reception after 1 ms. The recorded reliable p99 fell from
12.1-12.2 ms to **3.37-4.16 ms** across three runs, with p50 essentially
unchanged (834-839 us versus 805-818 us, within host variance) and the same
loss-free delivery. The remaining tail is still single-core app/reactor
contention — the SOLO and two-core measurements above remain the clean
baseline (1.2 ms and 0.86 ms) — but most of the descheduling window that
produced the 12 ms tail is gone. This is a before/after comparison against the
recorded baseline, not a same-session A/B; the mechanism matches the cause
identified above.

## What was tried and rejected

- Increasing the application-poll lease from 1 ms to 10 ms did not move the
  tail (p99 6.9-7.6 ms); the lease is not the trigger.
- Send-buffer backpressure is not involved: instrumented `sendmsg` retries saw
  zero EAGAIN/ENOBUFS events at 1 MiB.
- The reactor stealing user datagrams is rare and cheap: a whole run showed
  zero or two stolen batches, each processed in about 3 us.
- Per-iteration timing shows slow ping samples either spin in `takeInto` for
  several milliseconds with ~10 us gaps (the peer's reply is late) or are
  descheduled for 2-11 ms with only a few hundred spins. The host used for
  these runs reports a load average near 10 with active `kswapd0`/`kcompactd0`;
  the two-core run above shows the deschedules are the one-core app/reactor
  contention, not a DDS receive-path defect.
- A few 1 MiB reliable runs under that load timed out after 60 s even though
  the peer received every sample; the same build passed five consecutive
  runs afterwards. The tail and the timeout are environment-sensitive and
  need a quiet host to be attributed or fixed. The SOLO measurement above is
  the clean protocol baseline.

## Verification

- `wrong: 0` in all 18 runs; the probe checks every sequence number and the
  full payload.
- The 1 MiB runs use the same ReleaseFast adapter and library as the other
  evidence.
- The reliable and best-effort runs differ only in the reliability QoS.

## Reproduce

    zig build protocol-bench -Doptimize=ReleaseFast
    python3 -B bench/protocol/evidence/megabyte_ping_probe.py
    DDSZ_BENCH_SOLO=1 taskset -c 13 ./zig-out/bin/ddsz-protocol-bench pong 200 300 1048000 1 0 60
    DDSZ_BENCH_SOLO=1 taskset -c 12 ./zig-out/bin/ddsz-protocol-bench ping 200 300 1048000 1 0 60
    taskset -c 2,3 ./zig-out/bin/ddsz-protocol-bench pong 200 300 1048000 1 0 60
    taskset -c 0,1 ./zig-out/bin/ddsz-protocol-bench ping 200 300 1048000 1 0 60
