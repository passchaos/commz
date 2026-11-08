# commz vs iceoryx2: remaining gaps

Date: 2026-11-08. Reference checkout: `/home/passchaos/Work/iceoryx2` at
`69973dd2d`. commz state: `src/status.zig` and the tests in this tree.

This document is a gap analysis, not a claim that either library is better
overall. The measured 1:1 data plane is covered in
`iceoryx2-fair-comparison.md`; this file covers what commz does not have yet,
what it already leads on, and which gaps are worth closing first.

## Short version

- **Performance:** commz leads on the measured 1:1 SPSC data plane (latency,
  throughput, CPU per message). The remaining performance gaps are fan-out,
  memory efficiency for large payloads, MPMC contention and event-loop
  integration.
- **Functionality:** the largest gaps are n:m fan-out, automatic
  service/port discovery and dynamic ports, the event and blackboard patterns,
  request-response streaming, monitoring/CLI, configuration/attributes,
  typed payloads and language/platform coverage.
- **Where commz already leads:** direct single-block handoff, cached/compact
  SPSC ring, batched APIs, device memory (DMA-BUF/CUDA IPC/NVML), and a very
  small memfd-based lifecycle.

## Functional gaps

| Area | iceoryx2 | commz | Impact | Priority |
| --- | --- | --- | --- | --- |
| Topology | n publishers to m subscribers; every subscriber gets every sample; per-subscriber buffer/history | one ring per topic; `Topic.subscriber()` returns another cursor over the same ring, so multiple subscribers compete instead of receiving a copy | A second subscriber silently steals samples. This is the biggest semantic gap. | P0 |
| Service model / connect | `service_builder(...).create/open_or_create/open`; ports connect automatically by service name | topic segment + UDS control plane; the peer must receive the segment fd with `SCM_RIGHTS` and call `Topic.attach` | No automatic discovery/connect; every peer needs an out-of-band fd exchange. | P0 |
| Dynamic ports / late joiners | ports can be created/dropped at runtime; history can be delivered to late joiners; max publisher/subscriber counts | fixed topic geometry at create; attach is manual; only one transient-local latch sample | Late joiners cannot request history; no port registry or liveness per port. | P0/P1 |
| Messaging patterns | publish-subscribe, event, request-response (streaming responses), blackboard; pipeline planned | publish-subscribe + minimal request/reply | No event, blackboard or pipeline semantics; no first-class signal pattern. | P1 |
| Request-response | multiple clients/servers, active requests, streaming responses, fire-and-forget, user headers, payload alignment, safe overflow, backpressure strategy | one request/reply path, deadline, zero-copy request loan and reply view, raw/capnp/flatbuffers validation | No streaming/cancel/fire-and-forget/multiple server semantics. Deferred by design, but a real product gap. | P1 |
| Event pattern | `Notifier`/`Listener`, `EventId`, `WaitSet`, event multiplexing | `ipc/wakeup.EventFd` (same-process) + shared futex word (cross-process); no event IDs, no wait-set abstraction | No event-loop integration for cross-process peers; no signal fan-in. | P1 |
| Monitoring / introspection | node/port monitoring, dead-node cleanup, health-monitoring example, `iox2-service`/`iox2-node`/`iox2-config`/`iox2-link` CLIs | `Topic.stats()`, discovery registry, owner pid/pidfd and manual `reclaim(force)` | No live topology view, no automatic dead-node cleanup, no CLI. | P1 |
| Configuration / attributes | TOML config, global defaults, per-service settings, service attributes, domains, simulation clock | programmatic `CreateConfig`/`Qos` only | No config file, attributes or domain isolation. | P2 |
| Typed payloads | arbitrary `ZeroCopySend` types, slices, user headers, alignment, FlatBuffers schema path | raw bytes; fixed block header; inline <= 32 B; RPC validates capnp/flatbuffers bytes | Users must encode/serialize themselves; no alignment or user-header API. | P1 |
| QoS | history size, subscriber buffer size, safe overflow, max loaned/borrowed samples, max publishers/subscribers/nodes, backpressure | reliability, history keep_all/keep_last + depth, durability, deadline, lifespan, liveliness, overflow policies | commz has more policy names but less negotiation/enforcement (no per-subscriber buffer/history, no background timers). | P1 |
| Crash recovery | monitoring tokens, `try_cleanup_dead_nodes`, stale resource cleanup, connection corruption handling | owner pid/pidfd, generation guards, manual `reclaim(force)` | Recovery is manual; a crashed owner can leave a topic unusable until a peer reclaims it. | P1 |
| Access control | service permissions (chmod/chown), config | UDS/memfd permissions only | No per-service ACL for multi-user hosts. | P2 |
| Language bindings | Rust core + C, C++, Python bindings; cross-language examples | Zig only | No C ABI or bindings; limits adoption outside Project-Z. | P2 |
| Platforms | Linux x86_64/aarch64/32-bit, macOS, Windows, FreeBSD, QNX; PoC Android/bare-metal/VxWorks | Linux (memfd, eventfd, pidfd, `SCM_RIGHTS`, futex); macOS via `shm_open` + pipe + Unix control plane (compile-checked); Windows pending handle-based mapping/named pipe | Windows and non-Unix targets remain a real gap. | P2 |
| Tooling / ecosystem | examples for every pattern, book, CLI, CI, fuzzing, cross-language tests | unit/integration tests, benchmark, validation docs | Smaller ecosystem and less external validation. | P2 |

### Fan-out is a semantic difference, not just a missing feature

commz's `Topic` owns one queue. Two `Subscriber` values created from the same
topic both pop from that queue, so a sample is delivered to exactly one of
them. That is work-sharing, which is correct for request/reply but wrong for
publish/subscribe. iceoryx2 gives each subscriber its own queue/cursor, so
every subscriber sees every sample.

Two designs can close this:

1. **Broadcast ring with per-subscriber cursors.** The publisher writes each
   sample once; every subscriber keeps its own tail in a shared subscriber
   slot. A slow subscriber either skips to the oldest available sample or
   blocks the reclaim watermark. This preserves commz's one-write publish and
   zero-copy fan-out, and is the best fit for the current ring. It needs a
   subscriber registry, a slow-subscriber policy and a min-tail watermark
   before a block can be reused.
2. **Per-subscriber queues.** The publisher pushes a handle into each
   subscriber queue. This is simpler to reason about and gives independent
   buffering/overflow, but costs one shared-memory write per subscriber and
   more memory.

The broadcast ring is the more interesting option for a performance-focused
library; the per-subscriber queue is the lower-risk option.

## Performance gaps

| Dimension | Status | Evidence / next step |
| --- | --- | --- |
| 1:1 SPSC latency | commz leads | ring 240-246 ns vs iceoryx2 ipc 295-309 ns, local 270-280 ns; direct 68-90 ns. See `iceoryx2-fair-comparison.md`. |
| 1:1 throughput | commz leads | single-sample cross-process 13.8 M/s vs 2.54-2.70 M/s; batch 64 up to 137 M/s in-process. |
| CPU per message | commz leads | ring 483 ns vs iceoryx2 632 ns task-clock per delivered message; blocked subscriber ~0 CPU. |
| Fan-out cost | commz has no fan-out | iceoryx2 at 64 B, median of 3 runs: 291 ns with 0 extra subscribers, 352 ns with 2, 464 ns with 4 (non-receiving, safe overflow). Each additional subscriber adds roughly 30-45 ns to the publisher's round trip. A commz fan-out implementation must add per-subscriber work; the ~240 ns base leaves headroom. |
| Memory efficiency | commz trades memory for speed | the benchmark rounds `block_size` to a power of two: 4 KiB payload -> 8 KiB block, 1 MiB -> 2 MiB block (~2x waste). Exact 64-byte-aligned blocks halve the segment but cost 2-5% latency because `Arena.blockIndex` divides for non-power-of-two sizes. Replace the division with a reciprocal-multiply index to get both. |
| MPMC scaling | potential gap | commz 2x2 74.4 M/s vs SPSC 137 M/s; the shared free-list and ring CAS are the contention points. Per-producer free-list caches/sharding could recover part of it. iceoryx2's multi-port scaling is not directly comparable (its benchmark's extra ports do not publish). |
| Service/port lifecycle | commz leads on raw cost | commz `Topic.create` ~33 us, `dup+attach+deinit` ~12 us on this host. iceoryx2 service/port create/open measured milliseconds here, but the host's filesystem/load makes the absolute numbers noisy; the gap is structural (filesystem registry + monitoring vs memfd). |
| Wakeup / event loop | functional gap | commz uses eventfd in-process and futex cross-process; it has no cross-process eventfd passing and no WaitSet/Reactor. Blocked-wakeup latency was not measured against iceoryx2; both end in a kernel wait, but commz cannot plug a cross-process subscriber into `epoll` yet. |
| Many-topic scaling | not measured | commz uses one memfd + one mapping + one eventfd per topic; iceoryx2 uses a filesystem service registry and per-service data segments. Compare fd count, RSS and create time at 100/1000 topics. |

## Where commz already leads

- **1:1 data plane:** lower latency, higher throughput and lower CPU per
  message than iceoryx2 on the measured SPSC shapes.
- **Direct single-block handoff:** 68-90 ns one-way, 3.4-4.5x faster than
  iceoryx2 ipc. iceoryx2 has no equivalent specialized path.
- **Batch APIs:** `loanBatch`/`publishBatch`/`takeBatch`/`releaseBatch` merge
  index updates and CASes; iceoryx2's API is per-sample.
- **Device memory:** DMA-BUF, CUDA IPC/copy, synthetic topology and NVML probe
  are first-class; iceoryx2 is host shared memory only.
- **Lifecycle:** memfd + `SCM_RIGHTS` is much lighter than a filesystem service
  registry, at the cost of automatic discovery.

## Suggested order of work

**P0 — make the topology correct**

1. Subscriber registry + fan-out (broadcast ring with per-subscriber cursors,
   or per-subscriber queues) and a slow-subscriber policy.
2. Automatic connect: `open(name)` through the discovery broker returns the
   segment fd and a port slot; remove the manual offer/attach requirement for
   the common case.
3. Dynamic ports and late-joiner history: per-port registration, liveness and
   a bounded history replay.

**P1 — match the common iceoryx2 feature surface**

4. Event pattern (`Notifier`/`Listener` + event IDs) and a `WaitSet`-style
   multiplexer; pass the eventfd over `SCM_RIGHTS` for cross-process epoll.
5. Request-response: multiple clients/servers, streaming responses,
   fire-and-forget, user headers and payload alignment.
6. Monitoring/CLI: `commz topic list/stats`, live port topology, automatic
   dead-owner cleanup.
7. Typed payloads/user headers/alignment, and per-subscriber buffer/history/
   safe-overflow QoS.
8. Memory: reciprocal-multiply block indexing so exact block sizes are free;
   then consider MPMC per-producer free-list caches.

**P2 — ecosystem and portability**

9. Config file + service attributes/domains.
10. Stable C ABI and bindings.
11. macOS/Windows ports if the project scope expands beyond Linux.
12. Larger example/CI/fuzzing matrix.

## Caveats

- The performance numbers come from a shared `powersave` host; ratios are
  stable across payloads, absolute values move 10-20% between runs.
- The fan-out measurement uses iceoryx2's additional subscribers, which are
  connected but do not receive; it measures publisher-side fan-out cost, not
  end-to-end delivery to N active consumers.
- The lifecycle numbers for iceoryx2 are noisy because the service registry
  uses the filesystem; treat the order of magnitude, not the exact value.
- iceoryx2 is evolving (pipeline is planned, blackboard/event are already
  present); re-check the reference checkout before acting on a specific item.
