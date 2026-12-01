# Where receive time goes

`receive-throughput.md` showed the receiver running at roughly 60% of the
host's raw UDP ceiling, with the rest in user space. This note attributes that
user space with an in-tree measurement instead of a guess.

## Tool

`Participant`'s `receive path per-sample cost (diagnostic)` test builds a
reader, announces one remote writer, feeds synthetic RTPS datagrams through
`handleDatagram` and then drains the queue with `takeInto`. It reports
nanoseconds per sample, per datagram, and per take. The body is skipped at
comptime in Debug builds, so `zig build test` and `test-all` stay quiet; a
ReleaseFast test run prints four `COST` lines.

## Attribution

ReleaseFast, 20000 samples, unkeyed best-effort KEEP_ALL reader, arena and
queue capacity reserved so allocation is excluded:

| Datagrams | Payload | Matched | Enqueue ns/sample | ns/datagram | Take ns/sample |
| --- | --- | --- | --- | --- | --- |
| 32 samples | 256 B | yes | 238 | 7634 | 41 |
| 1 sample | 256 B | yes | 905 | 905 | 42 |
| 32 samples | 16 B | yes | 145 | 4642 | 36 |
| 32 samples | 16 B | no | 68 | 2203 | 0 |

The same diagnostic at `c112114`, after the 2.7 KiB datagram-feedback batch
stopped being zeroed on every receive and the lazy ACK work landed:

| Datagrams | Payload | Matched | Enqueue ns/sample | ns/datagram | Take ns/sample |
| --- | --- | --- | --- | --- | --- |
| 32 samples | 256 B | yes | 215 | 6891 | 44 |
| 1 sample | 256 B | yes | 410 | 410 | 44 |
| 32 samples | 16 B | yes | 134 | 4291 | 40 |
| 32 samples | 16 B | no | 54 | 1739 | 0 |

The one-sample datagram path fell from 905 ns to 410 ns because it paid the
feedback-batch zeroing once per sample; the 32-sample paths improve less
because the same work was already amortized. The per-sample split remains in
the same order: parsing and lookup about 54 ns, delivery about 80 ns, and
about 81 ns more for a 256-byte payload. The diagnostic is best-effort, so the
lazy ACK work does not show here; its reliable-path effect is in
`ack-feedback.md` and `ack-feedback-3rep.md`. These are single runs on a
loaded host; the direction of the change, not the exact nanoseconds, is the
signal.

Reading the table:

- Taking a queued sample costs about 42 ns and does not depend on the payload
  size. The consumer is not the bottleneck.
- Parsing the RTPS message, decoding each DATA submessage, the endpoint cache
  lookup and the per-sample mutex cost 68 ns per sample (2203 ns per
  datagram).
- Actual delivery (match loop, filters, instance bookkeeping, arena copy,
  queue append, queue-state publication) adds about 77 ns per sample for a
  16-byte payload.
- A 256-byte payload adds another 93 ns per sample. With allocation already
  excluded this is the cost of streaming the payload into the arena and
  reading it back, dominated by cache misses rather than memcpy throughput.
- A one-sample datagram costs 905 ns against 238 ns when 32 samples share the
  message, so the fixed per-message cost is roughly 670 ns. Batching on the
  sender is what amortizes it.

The earlier 4-byte estimate in `receive-throughput.md` (~100 ns per sample of
user space) is consistent with these numbers once the payload-size term and
the real socket path are included.

## Consequence

Two optimisations are worth considering next, in this order:

1. Hoist the per-message work (endpoint resolution, ignored-endpoint checks,
   the mutex) out of the per-sample loop. That is 68 ns of the 145 ns
   small-payload path, but it means restructuring `deliverUserPayload` so the
   lock spans a message while notifications and ACKs still run outside it.
2. Reduce the arena write cost for large payloads, for example by handing the
   received datagram buffer to the reader instead of copying each payload into
   a shared arena.

Neither is implemented here; this note records the measurement and the
ordering.

A later attempt to measure how much of the 68 ns is the mutex itself showed
that `deliverUserPayload` takes the participant lock in four places — the
plain delivery path plus the coherent-set paths — so "batch the lock per
message" is not a local change: it would have to prove every nested path stays
outside the batch. The measurement was abandoned and the source left
unchanged. That is why the delivery refactor is listed as an option with a
stated risk rather than as a pending task.
