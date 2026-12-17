# commz UDS control-plane validation — 2026-12-18

## Scope

This evidence covers the Unix-domain control plane and local discovery broker:

- UDS `SOCK_STREAM` control records with `SCM_RIGHTS` descriptor passing.
- Multi-descriptor `fd_offer` (up to `max_fds = 8`), single-fd wrapper cleanup,
  and deterministic cleanup of truncated/hostile descriptor batches.
- Linux abstract-namespace sockets and stale-path safety (never unlink a
  non-socket file).
- Blocking receive fast path, poll-driven `Reader`, nonblocking sends with
  poll retry on a full buffer, total deadlines, EINTR handling, batch send.
- Discovery broker poll event loop, persistent `BrokerSession`, O(1) name
  index, batched list replies, lazy TTL purge and slow partial-client timeout.
- Event and topic wake fd transfer over UDS, polling shared wake fds in a
  `WaitSet`, and eventfd wakeup of a cross-process blocking subscriber.
- RPC/participant reuse of broker sessions for multi-topic operations.

It does **not** cover network discovery, cross-machine transport, or a UDS
data-plane payload transport (user data remains in shared memory).

## Host and toolchain

- Host: aarch64 Linux, 14 logical CPUs (benchmark affinity CPUs 2/4),
  performance governor, shared host with load average ~18 during the runs.
- Toolchain: Zig 0.16.0.
- Baseline commit: `9fa1475` (benchmark added; UDS implementation before the
  optimization series).

## Commands

```sh
cd /nav_env/project-z/commz
zig build fmt-check -j2
(cd packages/ipc && zig build test -j2 --summary all)
(cd packages/discovery && zig build test -j2 --summary all)
zig build test -j2 --summary all
zig build uds-bench-build -j2
./zig-out/bin/commz-uds-bench --iterations 30000 --warmup 1000
```

## Test results

- `packages/ipc`: 163 pass, 1 skip (164 total).
- `packages/discovery`: 19 pass (19 total).
- Root `zig build test`: 68 pass, 1 skip (69 total), including 14 integration
  tests (1 skipped hardware test) and 1 Cap'n Proto RPC test.
- `zig build fuzz`: 4 pass (4 total).

Coverage added or extended:

- `packages/ipc/src/ipc/control.zig`: multi-fd round trip, single-fd wrapper
  rejection, batch send order, nonblocking partial-record reader, abstract
  socket round trip, stale regular-file path protection.
- `test/integration.zig`: hostile descriptor counts, truncated descriptor
  batches (`max_fds + 1`), multi-descriptor wrapper cleanup, UDS event wake fd
  transfer into a forked child and `WaitSet` poll, and UDS topic wake fd
  transfer waking a cross-process blocking subscriber.
- `packages/discovery/src/broker.zig`: persistent session reuse, slow partial
  client isolation, batched list replies (> one chunk), TTL purge, fan-out
  history and auto-connect.
- Root tests exercise RPC broker `Server.register`/`open`/`Client.open` and
  participant heartbeat/unregister paths after session reuse.

## Benchmark results

Raw output: `raw-uds-baseline.txt` and `raw-uds-final.txt` (three runs each,
median reported). See `bench/README.md` for the full mode list.

| Mode | baseline p50 | final p50 | final avg |
| --- | ---: | ---: | ---: |
| `pair` | 16.2 µs | 15.5 µs | 16.4 µs |
| `pair-fd` | 18.1 µs | 18.4 µs | 18.9 µs |
| `connect` | 23.0 µs | 22.4 µs | 27.8 µs |
| `broker-heartbeat` (one-shot) | 24.0 µs | 26.4 µs | 32.6 µs |
| `broker-lookup` (one-shot) | 24.8 µs | 27.6 µs | 32.9 µs |
| `broker-session-heartbeat` | n/a | 15.4 µs | 17.6 µs |
| `broker-session-lookup` | n/a | 17.0 µs | 18.4 µs |

Interpretation:

- The socket-pair fast path and fd passing are roughly flat within host noise;
  the main control-plane gain is correctness/capability (multi-fd, abstract
  sockets, safe stale-path handling, total deadlines, batch send, EINTR).
- The broker's poll event loop adds one `poll` + one nonblocking `recvmsg` to
  one-shot requests (about 2-3 µs p50 on this host) in exchange for concurrent
  persistent clients and slow-client isolation.
- Persistent `BrokerSession` removes connect/accept/close from each request and
  is about 40% lower p50 than the one-shot broker path in the same runs, and
  about 34% lower than the baseline one-shot broker.

## Caveats

- The host was shared with other builds (load average ~18); absolute numbers
  and p999 are noisy. Compare shapes measured in the same session.
- macOS compilation/behavior for the new Darwin paths was not executed in this
  run; the Linux test suite and integration tests passed.
- The event loop's concurrency and slow-client isolation are covered by unit
  tests, not by the latency microbenchmark.
