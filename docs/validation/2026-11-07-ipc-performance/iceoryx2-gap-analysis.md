# commz vs iceoryx2: remaining gaps

Date: 2026-11-08; updated 2026-11-15 after fan-out, discovery, RPC and macOS
runtime work. Reference checkout: `/home/passchaos/Work/iceoryx2` at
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
| Topology | n publishers to m subscribers; every subscriber gets every sample; per-subscriber buffer/history | fan-out topics with per-subscriber rings (`Topic.subscribe()`), per-subscriber overflow, late-joiner history and dead-subscriber reaping; the legacy `Topic.subscriber()` remains a single work-sharing cursor | Fan-out semantics are implemented; the remaining gap is the broadcast-ring/per-cursor performance design and per-port registry. | P1 |
| Service model / connect | `service_builder(...).create/open_or_create/open`; ports connect automatically by service name | topic segment + UDS control plane; broker and daemonless filesystem registry provide auto-connect by name; manual `SCM_RIGHTS` attach remains available | Automatic connect exists for both discovery modes; no global service/port model yet. | P1 |
| Dynamic ports / late joiners | ports can be created/dropped at runtime; history can be delivered to late joiners; max publisher/subscriber counts | fixed topic geometry at create; fan-out subscriber slots and bounded history support late joiners; no per-port registry | Geometry is still fixed; late-joiner history is bounded and fan-out only. | P1 |
| Messaging patterns | publish-subscribe, event, request-response (streaming responses), blackboard; pipeline planned | publish-subscribe + minimal request/reply | No event, blackboard or pipeline semantics; no first-class signal pattern. | P1 |
| Request-response | multiple clients/servers, active requests, streaming responses, fire-and-forget, user headers, payload alignment, safe overflow, backpressure strategy | request/reply with deadline, zero-copy request loan and reply view, streaming chunks, fire-and-forget, user headers/alignment, multiple servers and fan-out reply topics for multiple clients | Cancel, capability and pipelining remain deferred; active-request accounting is minimal. | P1 |
| Event pattern | `Notifier`/`Listener`, `EventId`, `WaitSet`, event multiplexing | `ipc/wakeup.EventFd` (same-process) + Linux futex/macOS ulock shared word; `ipc/event` provides event IDs and a wait-set on Linux | Event IDs/wait-set are Linux-only; cross-process eventfd passing is deferred. | P1 |
| Monitoring / introspection | node/port monitoring, dead-node cleanup, health-monitoring example, `iox2-service`/`iox2-node`/`iox2-config`/`iox2-link` CLIs | `Topic.stats()`, discovery registry/broker, `commz-cli` (broker and filesystem registry), owner pid/pidfd, `reapDeadTopics`/`reapDeadSubscribers` | No live topology view or background monitor loop; cleanup is explicit. | P1 |
| Configuration / attributes | TOML config, global defaults, per-service settings, service attributes, domains, simulation clock | programmatic `CreateConfig`/`Qos` only | No config file, attributes or domain isolation. | P2 |
| Typed payloads | arbitrary `ZeroCopySend` types, slices, user headers, alignment, FlatBuffers schema path | raw bytes; fixed block header; inline <= 32 B; application user headers and payload alignment; RPC validates capnp/flatbuffers bytes | Users must encode/serialize themselves; no generated typed topic API. | P1 |
| QoS | history size, subscriber buffer size, safe overflow, max loaned/borrowed samples, max publishers/subscribers/nodes, backpressure | reliability, history keep_all/keep_last + depth, durability, deadline, lifespan, liveliness, overflow policies; fan-out overflow policy is persisted in the segment | No per-subscriber buffer/history negotiation and no background timers. | P1 |
| Crash recovery | monitoring tokens, `try_cleanup_dead_nodes`, stale resource cleanup, connection corruption handling | owner pid/pidfd or `kill(pid,0)`, generation guards, `reclaim`/`reclaimIfStale`, dead-subscriber reaping, crashed latch-lock recovery | Recovery is still explicit; no automatic background monitor. | P1 |
| Access control | service permissions (chmod/chown), config | UDS/memfd permissions only | No per-service ACL for multi-user hosts. | P2 |
| Language bindings | Rust core + C, C++, Python bindings; cross-language examples | Zig only | No C ABI or bindings; limits adoption outside Project-Z. | P2 |
| Platforms | Linux x86_64/aarch64/32-bit, macOS, Windows, FreeBSD, QNX; PoC Android/bare-metal/VxWorks | Linux (memfd, eventfd, pidfd, `SCM_RIGHTS`, futex); macOS via `shm_open`, pipe eventfd and Darwin ulock, runtime-tested; Windows pending handle-based mapping/named pipe | Windows and non-Unix targets remain a real gap. | P2 |
| Tooling / ecosystem | examples for every pattern, book, CLI, CI, fuzzing, cross-language tests | unit/integration tests, `zig build fmt-check`, benchmark, validation docs, `commz-cli` for broker and filesystem registry | No fuzz target or C ABI; smaller ecosystem. | P2 |

### Fan-out status

Fan-out is implemented with per-subscriber queues: `Topic.subscribe()` claims a
subscriber slot and gives each subscriber its own ring, so every subscriber
receives every published sample. The implementation includes per-subscriber
overflow, bounded late-joiner history, dead-subscriber reaping, membership
epochs and in-flight detach guards. Compact SPSC fan-out rings can publish a
whole batch with one head store per subscriber.

The remaining performance question is whether to replace per-subscriber queues
with a broadcast ring plus per-subscriber cursors. The broadcast design writes
each sample once and lets a slow subscriber skip or hold the reclaim watermark;
it needs a min-tail watermark and a more complex slow-subscriber policy. The
current per-subscriber queue is simpler and already correct; benchmark it
before changing the data structure. The legacy `Topic.subscriber()` remains a
single work-sharing cursor for request/reply-style topics and must not be used
for publish/subscribe fan-out.

## Performance gaps

| Dimension | Status | Evidence / next step |
| --- | --- | --- |
| 1:1 SPSC latency | commz leads | ring 240-246 ns vs iceoryx2 ipc 295-309 ns, local 270-280 ns; direct 68-90 ns. See `iceoryx2-fair-comparison.md`. |
| macOS 1:1 latency | commz leads in the 2026-11-15 smoke comparison | same process 64 B: commz 101-106 ns vs iceoryx2 local 291-501 ns (median 320); cross process: 122-161 ns vs 275-349 ns (median 297). See `docs/validation/2026-11-15-macos-iceoryx2/README.md`. |
| 1:1 throughput | commz leads | single-sample cross-process 13.8 M/s vs 2.54-2.70 M/s; batch 64 up to 137 M/s in-process. |
| CPU per message | commz leads | ring 483 ns vs iceoryx2 632 ns task-clock per delivered message; blocked subscriber ~0 CPU. |
| Fan-out cost | implemented, needs current-host measurement | per-subscriber queues; compact SPSC fan-out batches one head store per subscriber. The 2026-11-08 iceoryx2 reference measured 291 ns with 0 extra subscribers, 352 ns with 2 and 464 ns with 4; re-run `--fanout`/`--fanout-throughput` on the current host before comparing. |
| Memory efficiency | exact blocks available | reciprocal-multiply block indexing makes non-power-of-two, 64-byte-aligned block sizes practical; the benchmark uses exact block sizes. |
| MPMC scaling | potential gap | commz 2x2 74.4 M/s vs SPSC 137 M/s; the shared free-list and ring CAS are the contention points. Per-producer free-list caches/sharding could recover part of it. iceoryx2's multi-port scaling is not directly comparable (its benchmark's extra ports do not publish). |
| Service/port lifecycle | commz leads on raw cost | commz `Topic.create` ~33 us, `dup+attach+deinit` ~12 us on this host. iceoryx2 service/port create/open measured milliseconds here, but the host's filesystem/load makes the absolute numbers noisy; the gap is structural (filesystem registry + monitoring vs memfd). |
| Wakeup / event loop | improved | eventfd/pipe in-process, Linux futex and macOS Darwin ulock cross-process; cross-process eventfd passing and a cross-process WaitSet/Reactor remain deferred. Re-measure blocked-wakeup latency on both platforms. |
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

1. ~~Subscriber registry + fan-out~~ **done:** per-subscriber queues with
   per-subscriber overflow, membership epochs, in-flight detach guards and
   late-joiner history. A broadcast-ring/per-cursor variant remains an
   optional performance experiment.
2. ~~Automatic connect~~ **done:** broker and daemonless filesystem registry
   both support `open(name)` and return the segment fd; manual attach remains
   available.
3. Dynamic ports: fan-out history and liveness are implemented, but topic
   geometry is still fixed at create and there is no per-port registry.

**P1 — match the common iceoryx2 feature surface**

4. Event pattern (`Notifier`/`Listener` + event IDs) and a `WaitSet`-style
   multiplexer; Linux is implemented, macOS uses Darwin ulock for the shared
   wake word. Cross-process eventfd passing remains deferred.
5. ~~Request-response~~ **mostly done:** multiple servers, streaming,
   fire-and-forget, user headers/alignment and multi-client fan-out replies
   are implemented; cancel, capability and pipelining remain deferred.
6. Monitoring/CLI: `commz-cli` supports broker and filesystem-registry listing,
   stats and reap; live topology and a background monitor loop remain.
7. Typed payloads: user headers/alignment are implemented; a generated typed
   topic API is still missing. Per-subscriber overflow is persisted.
8. ~~Memory: reciprocal-multiply block indexing~~ **done**; MPMC per-producer
   free-list caches remain a possible optimization.

**P2 — ecosystem and portability**

9. Config file + service attributes/domains.
10. Stable C ABI and bindings.
11. Windows port; macOS is implemented and runtime-tested for the mainline.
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
