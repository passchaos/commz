# commz

`commz` is Project-Z's **unified single-host communication middleware**. The
repository is split into focused packages under `packages/`; `src/` composes
them behind one backend-selecting API:

- shared-memory topics with loan/publish/take/release, n:m fan-out subscriber slots, late-joiner history, user headers and payload alignment;
- Unix-domain control plane with `SCM_RIGHTS` fd passing (multi-fd `fd_offer` up to 8 descriptors), Linux abstract sockets, batch send, blocking fast path plus poll-driven reader, generic descriptor offers (DMA-BUF/CUDA/eventfd) and peer credentials;
- minimal request/reply RPC over IPC topics;
- local discovery: daemonless filesystem registry with named `shm_open` segments, optional poll-driven UDS broker with persistent sessions, auto-connect by name, `Participant.createOrOpenTopic`, dynamic RPC `Server.open`/`Client.open` (broker or daemonless filesystem registry) with multi-server work sharing, and `commz-cli`/`commz-broker` tools;
- single-host device memory (DMA-BUF, CUDA IPC, topology, NVML).

Platforms: Linux is the primary target. macOS is supported through
`shm_open`/`mmap` shared memory, pipe-backed same-process wakeups, Darwin
`__ulock_wait`/`__ulock_wake` cross-process wakeups and the Unix-domain control
plane. The mainline unit tests and integration tests run natively on macOS;
Windows needs a handle-based shared-memory and named-pipe control-plane backend
and is not enabled yet.

Cross-machine transport, gRPC, Zenoh, MCAP, FlatBuffers RPC validation and
multi-node device adapters are **deferred**. Their source remains in the tree,
but they are not exported, not built by default and not part of the mainline
test graph. DDS and ROS 2 are first-class packages; the unified middleware
depends on them explicitly.

This repository is under active construction. **Do not assume any module is
complete unless the status table says so.** The source of truth is
`src/status.zig` and the tests that exercise it.

## Monorepo packages

`commz` is a monorepo. Generic building blocks live in packages under
`packages/`; the root `src/` is the final unified middleware that composes
them:

| Package | Contents |
| --- | --- |
| `packages/ipc` | Generic single-host IPC: shared-memory segments/arena/ring/topics, UDS control with `SCM_RIGHTS`, wakeups/events, QoS/types/service descriptors |
| `packages/discovery` | Local service discovery: registry, UDS broker, metadata persistence, daemonless filesystem registry; network discovery is deferred |
| `packages/device` | Special hardware memory: DMA-BUF, CUDA IPC, topology, NVML; NCCL/NVSHMEM/GPUDirect are deferred |
| `packages/ddsz` | DDS/RTPS protocol library (UDP/IPv6/TCP/TLS, discovery, XTypes/IDL, DDS-Security, RPC, persistence) with a same-host `packages/ipc` fast path |
| `packages/ros2-client` | ROS 2 client library built on ddsz (context, node, typed pub/sub, services, actions, parameters, graph discovery, `/clock`) plus `ros2-msg-gen` for `.msg/.srv/.action` → Zig code generation |

`src/` contains the unified `Middleware` facade (backend selection over
`local` IPC, DDS and ROS 2, with raw and ddsz-CDR typed topics), the local
participant, the local RPC layer and the repository status table.

The package dependency graph is:

```text
src/commz -> ipc, discovery, device, ddsz, ros2-client
discovery -> ipc
device    -> ipc
ddsz      -> ipc, discovery, vail -> vort
ros2-client -> ddsz
```

`vail` and `vort` are Project-Z sibling checkouts outside this monorepo (by
default `/nav_env/project-z/vail` and `/nav_env/project-z/vort`); ddsz points
at them with `../../../vail`, and vail's own `../vort` dependency resolves to
the sibling checkout. Each package is built and tested from its own directory:

```sh
zig build -Doptimize=ReleaseFast                    # unified middleware
cd packages/ipc && zig build test
cd packages/discovery && zig build test
cd packages/device && zig build test
cd packages/ddsz && zig build test -Doptimize=ReleaseFast
cd packages/ros2-client && zig build test
```

## Quick start

Use Zig 0.16.x and check out the pinned sibling dependencies.

```sh
tools/checkout-deps.sh
zig build test
tools/verify.sh quick
```

The [documentation index](docs/README.md) links to the middleware API,
package guides and verification commands.

## Scope

Mainline:

- `packages/ipc`: segment, arena, ring, topic, UDS control, wakeups/events,
  QoS/types/service descriptors.
- `packages/discovery`: local registry, UDS broker, metadata persistence,
  daemonless filesystem registry.
- `packages/device`: DMA-BUF, CUDA IPC, topology, NVML.
- `packages/ddsz`: DDS/RTPS with a same-host shared-memory fast path.
- `packages/ros2-client`: ROS 2 client and `.msg` code generation.
- `src`: unified middleware, local participant and local RPC.

Deferred:

- `transport`: TCP/TLS/HTTP2/3/WebTransport.
- `rpc` advanced: cancel, capability, pipelining, gRPC,
  FlatBuffers/protobuf/Parquet/Arrow codecs.
- `discovery` network: mDNS, SSDP, UDP gossip.
- `ros`: r2z bridge.
- `zenoh`: local key-expression adapter.
- `record`: MCAP recording/replay.
- `device` multi-node: NCCL, NVSHMEM, GPUDirect.

## Current status

| Module | Status | Notes |
| --- | --- | --- |
| `ipc/shm/abi` | implemented | Versioned fixed-layout segment/block/ring/handle ABI with bounds validation |
| `ipc/shm/segment` | implemented | `memfd_create` + `mmap(MAP_SHARED)` on Linux, `shm_open` on macOS, attach-by-fd, pidfd/`kill(pid,0)` owner liveness, stale reclaim preserving shared state, exact layout revalidation |
| `ipc/shm/allocator` | implemented | Bounded allocator with a compact flat free list for volatile topics (8-byte SPSC entries, 16-byte MPMC sequence ring, no block-header write on publish), a contiguous flat SPSC generation array (MPMC keeps per-block headers to avoid false sharing), direct single-block handoff without a claim store, batch alloc/release, refcount + generation use-after-free guard, optional statistics counters |
| `ipc/shm/ring` | implemented | Bounded Vyukov MPMC ring with 64-byte slots, inline payloads up to 32 B, reservation-based batch push/pop, a CAS-free SPSC fast path, and a compact cached SPSC mode that packs two handles per slot |
| `ipc/shm/topic` | partial | loan/publish/take/release, direct single-block handoff (`spsc` + one block), compact cached SPSC ring (two handles per slot when no timestamp is consumed), inline small-message path, batch publish/take/release, overflow policies, keep-last depth, best-effort degradation, timeout/deadline take with Linux futex and macOS ulock cross-process wakeup, local eventfd/pipe wakeup, cross-process topic wake fds passed over UDS, waiter-counted wake syscalls, lifespan expiry, transient-local latch, automatic/manual liveliness and deadline reporting, fan-out membership epochs, in-flight detach guards and persisted per-subscriber overflow; automatic broker wake-fd propagation and zio adapter deferred |
| `ipc/control` | implemented | Unix-domain control plane with `SCM_RIGHTS` (up to 8 descriptors per `fd_offer`), versioned records, split-record reassembly, blocking fast path + poll-driven `Reader` with total deadlines, batch send, Linux abstract sockets, stale-path socket-type check, QoS propagation and descriptor-leak resistance |
| `ipc/wakeup` | implemented | eventfd/pipe adapter with signal/drain/poll; wake descriptors can be exported/adopted over UDS `SCM_RIGHTS` for cross-process poll |
| `ipc/event` | partial | Event IDs, notifier/listener and wait-set with Linux futex and macOS Darwin ulock cross-process wakeups; same-process wait-sets poll eventfd/pipe, shared events with UDS-passed wake fds poll those fds, other shared wait-sets use bounded wait slices |
| `local/participant` | partial | Local topic ownership, broker/filesystem-registry `createOrOpenTopic`, heartbeat and deinit/destroy unregister; no cross-process participant registry |
| `ipc/core/endpoint` | scaffolded | Endpoint descriptor and reader/writer classification only; not wired into the participant lifecycle |
| `ipc/core/service` | partial | Canonical service/method/config descriptors shared by `commz.rpc`; local transport lives in `rpc/local.zig` |
| `ipc/core/qos` | partial | Policy values, overflow, history depth, best-effort, lifespan, transient-local durability, deadline-missed take, automatic publish liveliness + manual heartbeat/lease expiry; no background liveliness timers |
| `discovery/local` | partial | Local registry, poll-driven UDS broker (persistent sessions, O(1) name index, batched list replies, slow-client isolation) with `SCM_RIGHTS` fd transfer, heartbeat/TTL purge, durable metadata snapshots, daemonless filesystem registry listing; live owners re-register descriptors after restart |
| `rpc` | partial | Local request/reply, deadline, streamed reply chunks, one-way requests, spin-wait, zero-copy request loan and reply view, direct reply loan (`loanFinal`), fan-out reply topic for multiple clients, raw/Cap'n Proto payload validation; FlatBuffers and cancel/capability/protobuf/Parquet/Arrow/gRPC deferred |
| `device` | partial | DMA-BUF, CUDA alloc/copy/IPC/cross-process, synthetic topology, NVML GPU probe; NCCL/NVSHMEM/GPUDirect deferred |
| `dds` | partial | `packages/ddsz` RTPS/DDS with ROS 2 interop; same-host user data can use a `packages/ipc` shared-memory fast path |
| `ros2` | implemented | `packages/ros2-client`: context/node, typed pub/sub, services, actions, parameters, graph discovery, `/clock`, rosout, `.msg`/`.srv`/`.action` codegen |
| `middleware` | partial | Backend-selecting `Middleware` facade over local IPC, DDS and ROS 2 with raw/typed topics, send loans, received views, batching and reusable/direct CDR encoding ([API guide](docs/middleware.md)) |

### Deferred modules

These modules are retained for later work but are not in `src/root.zig`, not in
`src/tests.zig`, and not in the default `zig build test` graph.

| Module | Status | Notes |
| --- | --- | --- |
| `transport` | deferred | TCP, TLS, HTTP/2 h2c, HTTP/3 over QUIC, WebTransport adapters over `netz` + `vort` + `vail` |
| `rpc/advanced` | deferred | cancel, capability, pipelining, gRPC, FlatBuffers/protobuf/Parquet/Arrow codecs |
| `discovery/network` | deferred | mDNS, SSDP, UDP gossip |
| `ros` | deferred | Optional `r2z` ByteMultiArray, Trigger-service and Fibonacci-action bridges |
| `zenoh` | deferred | Local key-expression adapter subset |
| `record` | deferred | MCAP recording, replay and diagnostics via `mcap` |
| `device` multi-node | deferred | NCCL, NVSHMEM, GPUDirect adapters |

## Milestones

| Milestone | State |
| --- | --- |
| 1. Local IPC MVP | Implemented: shm arena, UDS + `SCM_RIGHTS`, loan/publish/take/release, lock-free ring, cross-process futex wakeup, local eventfd wakeup, refcount/generation, stale reclaim, QoS overflow/lifespan/depth |
| 2. Minimal local RPC | Partial: request/reply, deadline, raw/Cap'n Proto payload validation; FlatBuffers and cancel/capability deferred |
| 3. Local discovery | Partial: registry + UDS broker + TTL purge + metadata snapshots; descriptor persistence absent |
| 4. Device memory | Partial: DMA-BUF, CUDA IPC, topology model, NVML; NCCL/NVSHMEM/GPUDirect deferred |
| 5. QoS | Partial: policy values + transient-local latch + deadline/liveliness reporting; no background timers |
| 6. Package split and unified middleware | Implemented: `ipc`/`discovery`/`device` packages, DDS local IPC fast path, ROS 2 package, backend-selecting `Middleware` |
| 7. Deferred expansion | Not started: cross-machine transport, gRPC, Zenoh, MCAP, multi-node device adapters |

## Local IPC design (implemented milestone)

- **Control plane:** Unix-domain sockets carry only fixed-size, versioned
  `ControlMessage` records. A `memfd` segment descriptor is transferred with
  `SCM_RIGHTS`; the receiver validates the record before mapping. A generic
  `fd_offer` carries up to 8 descriptors in one record. Sends are
  nonblocking (`MSG_DONTWAIT`) with a bounded `poll` wait only on a full send
  buffer; the blocking receive fast path uses one `recvmsg` and falls back to
  `poll` only for partial records. Linux abstract sockets are supported via
  `Server.initAbstract`/`connectAbstract`; stale path replacement refuses to
  unlink a non-socket file.
- **Data plane:** one `memfd` mapped `MAP_SHARED`. The segment header contains
  layout, counters and atomics. Blocks are fixed-stride and never contain host
  pointers.
- **Handles:** `{ segment_id, generation, offset, length }` (24 bytes). Every
  handle is validated for segment id, alignment, range, length and generation
  before memory is touched.
- **Lifetime:** allocation bumps the block generation; release bumps it again.
  Stale or forged handles therefore fail validation. The queue owns one reference
  per published block; `take` transfers it and `release` drops it.
- **Queue:** bounded, power-of-two, lock-free MPMC ring (Vyukov algorithm)
  with 64-byte slots. Topics created with `spsc = true` use a CAS-free
  single-producer/single-consumer fast path; `block_count = 1` selects a
  single-block allocator fast path. When such a topic is also `keep_all` /
  `block` / volatile with no lifespan, it uses the **direct single-block
  handoff**: the block state is the queue, the ring is bypassed, and a
  publish/take hop transfers only the block header cache line. Overflow is
  policy-driven: `drop_newest`, `drop_oldest`, or `block` (loan stays
  retryable).
- **Wakeup:** publishers increment a shared futex word for cross-process
  wakeups. Topics created in-process also own an eventfd (`Topic.wakeFd()`), so
  subscribers can wait in a `poll`/`epoll` loop via `Topic.waitEvent()`.
  Publishers only signal when a matching waiter is registered, which keeps the
  active ping-pong path syscall-free. Event and topic wake descriptors can be
  transferred over UDS with `exportWakeFds`/`attachWithWakeFds` and polled by a
  cross-process waiter/`WaitSet`; automatic broker wake-fd propagation is not
  wired yet.
- **Batch:** `Publisher.loanBatch`/`publishBatch` allocate and enqueue multiple
  block samples with one free-list CAS and one ring-head update;
  `Subscriber.takeBatch`/`Received.releaseBatch` pop/release multiple samples,
  and the freed blocks are linked locally and pushed with one CAS.
- **Cache lines:** the ring head and tail live on separate cache lines, and
  statistics counters can be disabled per topic (`track_stats = false`) to keep
  the hot path free of extra atomic RMWs.
- **Crash cleanup:** the segment records the owner pid. `reclaim()` uses
  `pidfd_open` liveness, bumps the segment generation, rebuilds the free list and
  resets the ring, so handles issued before a crash cannot validate.

### Shared-memory layout

```
offset 0                     SegmentHeader (384 B, explicit padding, magic/version)
offset ring_offset           RingSlot[capacity] (128 B each, two cache lines)
offset data_offset           BlockHeader[block_count] + payload (block_size each)
```

The ABI is asserted at compile time in `src/abi.zig`: sizes, alignments and
field offsets are fixed and must not drift.

### Minimal example

```zig
const std = @import("std");
const commz = @import("commz");

var topic = try commz.shm.Topic.create(std.testing.allocator, .{
    .name = "camera/front",
    .block_size = 4096,
    .block_count = 64,
    .ring_capacity = 32,
});
defer topic.deinit();

var publisher = topic.publisher();
var subscriber = topic.subscriber();

var loan = try publisher.loan();
@memcpy(loan.payload[0..4], "ping");
try loan.setLength(4);
_ = try publisher.publish(&loan);

if (try subscriber.take()) |received| {
    defer received.release();
    std.debug.print("payload: {s}\n", .{received.payload});
}
```

Cross-process attachment uses the control plane:

```zig
// sender
const message = try commz.ipc.control.ControlMessage.initOffer(
    topic.name(), topic.segmentId(), layout, block_size, block_count, ring_capacity, generation,
);
try connection.sendOffer(message, topic.segmentFd());

// receiver
var offer = try connection.receiveOffer();
var attached = try commz.shm.Topic.attach(allocator, offer.fd, .{});
```

## Minimal local RPC (partial)

`commz.rpc` layers a local request/reply service over two IPC topics
(`<service>/request`, `<service>/reply`):

- `Server` owns the two segments and dispatches method ids to handlers.
- `service.Config.max_clients` controls reply fan-out. The default `1` keeps the
  single-subscriber fast path; values above one create a fan-out reply topic so
  every client receives every reply and filters by request id instead of
  stealing another client's reply.
- `Client` publishes a `wire.RequestHeader` + payload loan and receives a
  `wire.ReplyHeader` + payload sample. `call` is the unary helper;
  `sendRequest` / `receiveReply` allow split-phase use.
- Deadlines are absolute epoch nanoseconds in the request header; expired
  requests are rejected by the server and clients return `DeadlineExceeded`.
- Payloads are validated according to `wire.Codec`: `raw`, Cap'n Proto flat
  messages (`cpz`) before a handler sees them.
- Handlers can write the reply directly into a loaned block with
  `ReplySink.loanFinal(payload_len)`, avoiding the `sendFinal` staging copy for
  generated replies; a handler error cancels the staged loan.
- `schemas/ping.capnp` is compiled by `cpzc` at build time; `test/rpc_capnp.zig`
  encodes a typed `Ping` request, runs a unary RPC, and decodes the typed reply.


Streaming, cancel, capability, pipelining, gRPC and the
protobuf/Parquet/Arrow codecs are deferred. `src/rpc/grpc.zig`,
`test/rpc_grpc.zig`, `test/rpc_pbz.zig`, `test/rpc_parquet.zig` and
`test/rpc_arrow.zig` remain in the tree but are not built.

## Local discovery (partial)

- `discovery.registry.Registry` is the in-process name/metadata registry.
- `discovery.broker.Broker` serves a Unix-domain socket through a single-threaded
  poll event loop. It stores registered segment descriptors, including the
  memfd; `lookup` returns the descriptor with `SCM_RIGHTS`, so the caller can
  attach the topic directly. Lookup/unregister use an O(1) name index, list
  replies are batched, persistent connections may carry multiple requests, and
  partial records from a slow client are isolated and retired after a bounded
  timeout.
- `discovery.broker.Client` provides one-shot `registerTopic`, `lookup`,
  `unregister`, `heartbeat`, `list` and `shutdown`; `Client.openSession()` /
  `discovery.broker.Session` reuse one connection for repeated operations.
  Registration is rejected when the name already exists; unregister closes the
  stored descriptor. RPC server/client and participant heartbeat paths reuse a
  session for multi-topic operations.
- `Broker.run`/`runWithTtl` use the poll event loop; `serveOnce`/
  `serveOnceWithTtl` remain single-connection helpers for tests and embedding.
  Expired registrations are purged lazily when the TTL deadline passes, without
  scanning every entry on each request.
- `discovery.persist` saves/loads registry metadata snapshots with a bounded
  binary format. Descriptors/fds are not persisted; a loaded snapshot is
  metadata-only and must be re-registered by a live owner.

`discovery.mdns`, `discovery.ssdp`, `discovery.gossip` and `discovery.udp`
remain in the tree as deferred network-discovery code.

## QoS semantics (partial)

- `reliability`, `history` (`keep_last` depth), `overflow`, `lifespan` and
  `deadline` values are validated.
- `durability = transient_local` latches the last published sample in the
  segment header with an extra block reference. New subscribers can call
  `Subscriber.takeLatched()`; `Topic.clearLatch()` releases it.
- `liveliness = automatic` refreshes the timestamp on every publish;
  `Topic.heartbeat()` supports `manual_by_topic`/`manual_by_node`.
  `livelinessAlive(lease)` and `livelinessExpired()` report lease validity.
- `Topic.deadlineMissed(now)` reports whether the configured interval since the
  last publish has been exceeded; `Subscriber.takeDeadline()` enforces the
  deadline by returning `DeadlineMissed` when the wait expires.
- Background liveliness timers and deadline callbacks are not implemented;
  callers poll `livelinessExpired()`/`deadlineMissed()`.

## Device memory (partial)

`device.dmabuf` implements Linux DMA-BUF handling:

- `DmaBuf.createFromMemfd` wraps a sealed memfd through `/dev/udmabuf`.
- `DmaBuf.createFromHeap` allocates from `/dev/dma_heap/system` when the process
  has permission (typically root-only).
- `DmaBuf.fromFd` adopts a descriptor received over `SCM_RIGHTS`; `slice()` maps
  it `MAP_SHARED`, and `sync()` brackets CPU access with `DMA_BUF_IOCTL_SYNC`.
- `MemoryHandle` uses `domain = .device`, `kind = .dma_buf_fd`, with offset/length
  and no host pointer.

`device.topology` is a validated in-memory device/link model using
`DeviceLinkKind` (PCIe/NVLink/XGMI/CXL/network), with memory-domain masks,
direct-link lookup and bounded path reachability. It does not probe hardware.
`device.nvml` dynamically loads `libnvidia-ml.so.1` and probes GPU count,
name and PCI bus id.

`device.cuda_ipc` dynamically loads `libcudart` and exposes device allocation,
host/device copies, `cudaIpcGetMemHandle` and `cudaIpcOpenMemHandle`/close.
Allocation, copies, handle generation and cross-process opening are tested on a
real GPU. The cross-process test launches `commz-cuda-ipc-child` with `execve`
because CUDA contexts cannot be used across `fork`.

`device.nccl`, `device.nvshmem` and `device.gpudirect` remain in the tree as
deferred multi-node/multi-device adapters. NVLink/NVSwitch are physical
interconnects; commz only plans to adopt vendor APIs.

## Validation

```sh
zig build fmt-check
zig build test
zig build fuzz
```

Architecture and layer rules are in `docs/architecture.md`; the dated evidence
index is `docs/validation/README.md`.

`zig build fuzz` runs bounded randomized parser tests for control records,
segment layout, RPC headers and message handles.

`zig build fmt` formats the tree; `zig build fmt-check` verifies formatting
without modifying files.

The combined quick gate in tools/verify.sh covers:

- ABI layout/validation, allocator exhaustion, stale/foreign/misaligned handles.
- Ring FIFO/full/empty/wrap, all overflow policies, keep-last depth, best-effort
  degradation, forged ring entries, timeout take, lifespan, transient-local
  latch, liveliness/deadline reporting.
- SPSC ring fast path and single-block allocator fast path.
- Fan-out membership epochs, detach in-flight guards, live-idle subscriber
  retention, persisted per-subscriber overflow and late-joiner history.
- Eventfd signal/drain/poll, event notifier/listener and wait-set, local
  publish wakeup, Linux futex wakeup and macOS Darwin ulock cross-process
  wakeup, and cross-process event/topic wake fd passing over UDS into a
  polling wait path.
- Zero-allocation assertion for the publish/take/release hot path.
- UDS control records, split-record reassembly, `SCM_RIGHTS` transfer,
  multi-descriptor `fd_offer` up to the protocol limit, truncated-descriptor
  cleanup, Linux abstract sockets, stale non-socket path protection and
  live/stale socket paths.
- Forked-child attach, cross-process publish/take, four-producer MPMC stress,
  crashed-owner reclaim.
- Minimal RPC unary/deadline/codec paths, malformed/oversized requests and
  multiple clients sharing a fan-out reply topic.
- Generated `cpz` typed unary round trips.
- Broker heartbeat refresh and TTL purge of expired registrations, persistent
  session reuse, batched list replies, slow partial-client isolation; registry
  metadata snapshots.
- DMA-BUF `SCM_RIGHTS` transfer, CUDA allocation/copy/handle and cross-process
  open via `execve`.
- A synthetic host + two-GPU PCIe/NVLink topology with path and domain checks.
- NVML probes the local GPU name and PCI bus id.
- QoS `takeDeadline` rejects an empty wait with `DeadlineMissed`.

Deferred transport/ROS/Zenoh/MCAP and advanced RPC tests are not part of this
gate.

`docs/validation/2026-11-03-ipc-mvp/README.md` records the original IPC MVP
command output.

## Performance

```sh
zig build bench
./zig-out/bin/commz-ipc-bench --payload 64 --iterations 2000000 --warmup 10000
./zig-out/bin/commz-ipc-bench --throughput --payload 64 --iterations 2000000
./zig-out/bin/commz-ipc-bench --processes --payload 64 --iterations 500000 --warmup 1000
zig build uds-bench -- --iterations 30000 --warmup 1000
```

The default benchmark is a two-thread, zero-copy ping-pong over two topics,
with CPU pinning and SPSC/single-block/statistics-off configuration. A topic
with `spsc = true`, one block, `keep_all`, `block` overflow and volatile
durability uses the **direct single-block handoff**: the block state is the
queue, so the ring is not touched and each hop transfers one cache line instead
of two. It reports round-trip and one-way latency (avg/p50/p99/p999) plus
throughput. `--throughput` runs a one-producer/one-consumer throughput test;
`--processes` runs the same ping-pong across a fork + `SCM_RIGHTS` boundary.

`commz-uds-bench` measures the UDS control plane and discovery broker:
persistent socket-pair ping-pong (`pair`, `pair-fd`), one-shot
connect/accept/reply (`connect`), one-shot broker requests (`broker-*`) and
persistent `BrokerSession` requests (`session-*`). Baseline/final numbers and
host caveats are recorded in `bench/README.md` and
`docs/validation/2026-12-18-uds-control/README.md`.

On the 2026-11-08 validation host (i9-13900K, powersave, CPUs 2/4, shared with
other builds), with `--total-timing` (total-loop timing, the same convention as
iceoryx2's benchmarks), commz measured 68-90 ns one-way for 1 B / 64 B / 4 KiB /
1 MiB payloads through the direct handoff, and 240-246 ns through the general
ring path. Cross-process ring ping-pong was 244-255 ns one-way. The same-host
iceoryx2 reference measured 295-309 ns (`ipc`), 270-280 ns (`local`),
323-340 ns (`ipc_threadsafe`) and 352-362 ns across a real process boundary
(our harness in `docs/validation/2026-11-07-ipc-performance/harness/`). The
corrected fair comparison therefore finds: the direct path is **3.4-4.5x
faster** than iceoryx2 `ipc`; the general ring path is **1.23-1.28x faster**
than `ipc`, **1.12-1.15x faster** than `local`, and **1.42-1.46x faster**
cross-process. `track_stats` costs 0-10% on the ring. An earlier version of
this comparison reported the ring path as 1.1-1.3x slower; that run measured a
Debug build of the commz library because `zig build bench` did not install a
release build, and timed each iteration instead of the whole loop. The
benchmark step now always builds a `ReleaseFast` commz module.

commz's batched throughput (155-165 M messages/s) is a different workload that
iceoryx2's ping-pong benchmark does not measure; single-sample cross-process
throughput is 13.8 M/s versus 2.54-2.70 M/s for the iceoryx2 cross-process
harness. iceoryx2 also provides dynamic ports, multiple endpoints, history/QoS
and service management that the fixed SPSC benchmark does not exercise. The
claim is a faster data plane and high batched throughput, not feature parity;
see `docs/validation/2026-11-07-ipc-performance/iceoryx2-fair-comparison.md`.
The remaining functional and performance gaps (event/blackboard patterns,
typed payloads, C ABI/bindings, Windows and MPMC scaling) are tracked in
`docs/validation/2026-11-07-ipc-performance/iceoryx2-gap-analysis.md`.
Minimal RPC measured ~163-165 ns one-way at 64 B with `callView` or
`loanRequest` + zero-copy reply view, ~246 ns for the copying client and
~346 ns on the ring path. iceoryx2's `benchmark-request-response` measured
~400 ns, but it sends a zero-size request and a zero-copy response, so the fair
zero-copy analog is commz's loan path (~2.4x faster); `--rpc-copy` was ~0.79 µs
for 4 KiB because the copies dominate. Throughput was ~158.1 M
messages/s for 1 B block-backed (~28 M/s through the inline path), ~157.9 M/s
for 64 B, ~155.5 M/s for 4 KiB and ~118.6 M/s for 1 MiB (1024 blocks up to
64 KiB with batch 64, 256 blocks above with batch 32; alternating A/B medians
on a shared host). The
flat free-list allocator (volatile topics) raised 64 B throughput from
~16.5 M/s and 4 KiB from ~14.5 M/s; the block-only batch writer, the
cached-index/compact SPSC ring (block-only topics) and fused flat-block release
took 64 B / 4 KiB from ~46.6/39.4 M/s to ~104.9/77.0 M/s, and batched inline
publish/take took 1 B from ~19.0 to ~27.9 M/s. Moving `free_lock` to the
consumer-owned ring-tail line and dropping the consumer's `free_head` guard
load added another ~8-10% at batch 32-64; fusing the compact ring pop with
`Received` construction (`takeCompactBatch`) added another ~10-12% for 1 B /
64 B / 1 MiB. Flat SPSC generations moved to a contiguous array after the data
region (ABI minor 10), so validation/release no longer chase 8 KiB-strided
block headers: 4 KiB +89.5% in-process and +85.6% cross-process, 1 MiB
+38.4% / +21.7%. See
`docs/validation/2026-11-07-ipc-performance/flat-free-list.md`,
`docs/validation/2026-11-07-ipc-performance/cached-ring.md`,
`docs/validation/2026-11-07-ipc-performance/compact-ring.md`,
`docs/validation/2026-11-07-ipc-performance/inline-batch.md`,
`docs/validation/2026-11-07-ipc-performance/free-lock-placement.md`,
`docs/validation/2026-11-07-ipc-performance/take-fusion.md` and
`docs/validation/2026-11-07-ipc-performance/generation-array.md`. MPMC throughput
was ~68.6-98.1 M messages/s for 2x2 / 4x4 64 B, ~72.3-98.2 M/s for 4 KiB and
~60.0-76.5 M/s for 1 MiB; the fused MPMC block take added ~5% at 64 B and
~3-8% at 1 MiB, while flat MPMC keeps per-block header generations to avoid
false sharing. Cross-process throughput was ~156 M/s for 1 B and
~161.4/154.8/105.2 M/s for 64 B / 4 KiB / 1 MiB. See `bench/README.md`,
`docs/validation/2026-11-07-ipc-performance/README.md`,
`docs/validation/2026-11-07-ipc-performance/raw-generation-array-ab-2026-11-08.txt`,
`docs/validation/2026-11-07-ipc-performance/raw-take-fusion-ab-2026-11-08.txt`
and `docs/validation/2026-11-07-ipc-performance/raw-free-lock-ab-2026-11-08.txt`
for commands, raw output and caveats.

This is a microbenchmark, not a general claim of superiority. The low-latency
numbers use a short spin window; an idle consumer can call `takeBlocking` (or
set `spin_ns = 0`) to sleep on eventfd/futex with near-zero CPU, trading the
~100 ns hot path for microsecond wakeups.

A 2026-11-15 macOS 26.6.2 (aarch64) smoke run measured 101 ns one-way for 64 B
through the direct handoff, 158.5 M msgs/s at 64 B and 191.5 M msgs/s at 4 KiB
through the throughput path, and 284 ns one-way for a two-subscriber fan-out.
In the same-host comparison against iceoryx2 `bca7c77` (unpinned; iceoryx2's
macOS affinity path was patched out), commz measured about 3.0x lower
same-process latency and 2.1-2.5x lower cross-process latency; the raw commands
and samples are in `docs/validation/2026-11-15-macos-iceoryx2/README.md`.
The macOS per-iteration clock is too coarse for p50/p99, so those runs use
`--total-timing`; see `bench/README.md` for commands and caveats. The Linux
numbers below remain the reference comparison and predate the fan-out and
macOS wakeup work.

## Dependencies

`cpz` validates Cap’n Proto RPC payloads. The DDS package uses `vail`
for cryptography. `vail` depends on `vort`. The pinned revisions and sources
are in [the dependency manifest](tools/dependencies.tsv).

## Boundaries

Commz targets a single host. The DDS and ROS 2 packages implement RTPS for
interop and can select shared memory for same-host endpoints. The unified
facade binds to the IPv4 loopback interface by default. Generic cross-machine
transport, network discovery and vendor multi-node adapters remain deferred.
The shared-memory region assumes trusted same-host participants.
