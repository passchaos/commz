# commz

`commz` is Project-Z's unified communication layer. It targets iceoryx2 / Zenoh /
ROS-like semantics for local IPC, local RPC and cross-machine transport while
keeping one endpoint/topic/service model across shared memory, network transports
and heterogeneous device memory.

This repository is under active construction. **Do not assume any module below
is complete unless the status table says so.** The source of truth is
`src/status.zig` and the tests that exercise it.

## Current status

| Module | Status | Notes |
| --- | --- | --- |
| `shm/abi` | implemented | Versioned fixed-layout segment/block/ring/handle ABI with bounds validation |
| `shm/segment` | implemented | `memfd_create` + `mmap(MAP_SHARED)`, attach-by-fd, pidfd owner liveness, stale reclaim |
| `shm/allocator` | implemented | Bounded intrusive free list, refcount + generation use-after-free guard |
| `shm/ring` | implemented | Bounded Vyukov multi-producer/multi-consumer ring |
| `shm/topic` | partial | loan/publish/take/release, overflow policies, keep-last depth, best-effort degradation, timeout/deadline take with cross-process futex wakeup, lifespan expiry, transient-local latch, automatic/manual liveliness and deadline reporting; no zio event-source adapter |
| `ipc/control` | implemented | Unix-domain control plane with `SCM_RIGHTS`, versioned records, descriptor-leak resistance |
| `core/participant` | partial | Local topic ownership only |
| `core/qos` | partial | Policy values, overflow, history depth, best-effort, lifespan, transient-local durability, deadline-missed take, automatic publish liveliness + manual heartbeat/lease expiry; no background liveliness timers |
| `discovery` | partial | Local registry, UDS broker with `SCM_RIGHTS` fd transfer, heartbeat/TTL purge, mDNS/SSDP responder/browser loops, UDP gossip, and durable metadata snapshots; broker descriptor persistence absent |
| `rpc` | partial | Local request/reply, server streaming, cancel, deadline, capability, raw/Cap'n Proto/FlatBuffers/protobuf/Parquet/Arrow IPC validation (including full Arrow record-batch decode), `cpz.rpc` question tracking, generated cpz/pbz/fbz schemas, and a gRPC unary adapter over `netz`; no full wire events/capability lifetimes |
| `transport` | partial | TCP, TLS (test identity + PEM cert/key/CA files), HTTP/2 (h2c), HTTP/3 over QUIC and WebTransport frame adapters over `netz` + `zio`, all with optional LZ4 frame compression; RDMA/DPDK absent |
| `device` | partial | DMA-BUF, CUDA alloc/copy/IPC/cross-process, synthetic topology, NVML GPU probe, dynamic NCCL/NVSHMEM/GPUDirect adapters; vendor libraries absent on this host |
| `record` | partial | MCAP recording, file persistence, replay and diagnostics via `mcap`; no live recording daemon |
| `ros` | partial | Optional `r2z` bridge maps commz payloads to `std_msgs/ByteMultiArray` with QoS translation, provides a `std_srvs/Trigger` service bridge and an `example_interfaces/Fibonacci` action bridge; built with `-Dros=true` |
| `zenoh` | partial | Local key-expression adapter subset (`KeyExpr`, put/subscribe over commz IPC); no Zenoh wire protocol |

## Milestone progress

| AGENTS milestone | State |
| --- | --- |
| 1. Local IPC MVP | Implemented: shm arena, UDS + `SCM_RIGHTS`, loan/publish/take/release, lock-free ring, cross-process futex wakeup, refcount/generation, stale reclaim, QoS overflow/lifespan/depth |
| 2. Local RPC | Partial: request/reply, server streaming, cancel, deadline, capability, raw/Cap'n Proto/FlatBuffers/protobuf/Parquet/Arrow IPC validation (including full Arrow record-batch decode), `cpz.rpc` question tracking, generated cpz/pbz/fbz schemas, gRPC unary adapter and large-data payloads; no full wire events/capability lifetimes |
| 3. Cross-machine transport | Partial: TCP, TLS (test identity + PEM cert/key/CA), HTTP/2 (h2c), HTTP/3 over QUIC and WebTransport adapters over `netz`+`zio`, with LZ4 frame compression; RDMA/DPDK absent |
| 4. QoS/discovery | Partial: QoS policy + transient-local latch + deadline-missed take + automatic/manual liveliness reporting + local registry + UDS broker with TTL purge + mDNS/SSDP + UDP gossip + durable metadata snapshots; no broker descriptor persistence or automatic liveliness enforcement |
| 5. Device | Partial: DMA-BUF, CUDA alloc/copy/IPC/cross-process, synthetic topology + NVML probe, dynamic NCCL/NVSHMEM/GPUDirect adapters; vendor libraries absent on this host |
| 6. ROS2/Zenoh/record | Partial: MCAP recording/replay + optional `r2z` ByteMultiArray, Trigger-service and Fibonacci-action bridges + local Zenoh key-expression adapter subset; no Zenoh wire protocol |
| 7. Optional RDMA/DPDK | Not started |

## Local IPC design (implemented milestone)

- **Control plane:** Unix-domain sockets carry only fixed-size, versioned
  `ControlMessage` records. A `memfd` segment descriptor is transferred with
  `SCM_RIGHTS`; the receiver validates the record before mapping.
- **Data plane:** one `memfd` mapped `MAP_SHARED`. The segment header contains
  layout, counters and atomics. Blocks are fixed-stride and never contain host
  pointers.
- **Handles:** `{ segment_id, generation, offset, length }` (24 bytes). Every
  handle is validated for segment id, alignment, range, length and generation
  before memory is touched.
- **Lifetime:** allocation bumps the block generation; release bumps it again.
  Stale or forged handles therefore fail validation. The queue owns one reference
  per published block; `take` transfers it and `release` drops it.
- **Queue:** bounded, power-of-two, lock-free MPMC ring (Vyukov algorithm).
  Overflow is policy-driven: `drop_newest`, `drop_oldest`, or `block` (loan stays
  retryable).
- **Crash cleanup:** the segment records the owner pid. `reclaim()` uses
  `pidfd_open` liveness, bumps the segment generation, rebuilds the free list and
  resets the ring, so handles issued before a crash cannot validate.

### Shared-memory layout

```
offset 0                     SegmentHeader (256 B, explicit padding, magic/version)
offset ring_offset           RingSlot[capacity] (48 B each)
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

## Validation

```sh
zig fmt .
zig build test
```

The current gate covers 120 tests:

- ABI layout/validation, allocator exhaustion, stale/foreign/misaligned handles.
- Ring FIFO/full/empty/wrap, all overflow policies, keep-last depth, best-effort
  degradation, forged ring entries, timeout take, lifespan, transient-local
  latch, liveliness/deadline reporting.
- UDS control records, `SCM_RIGHTS` transfer, fd-leak resistance, live/stale
  socket paths.
- Forked-child attach, cross-process publish/take, four-producer MPMC stress,
  crashed-owner reclaim.
- RPC unary/streaming/cancel/deadline/capability/codec paths, forked RPC client,
  `cpz.rpc` question tracking.
- TCP, TLS, HTTP/2 h2c, HTTP/3 over QUIC and WebTransport loopback round trips,
  plus LZ4 frame compression round trips.
- Zenoh key-expression matching and local put/subscribe over commz topics.
- Broker heartbeat refresh and TTL purge of expired registrations.
- A synthetic host + two-GPU PCIe/NVLink topology with path and domain checks.
- Dynamic NCCL/NVSHMEM adapters report missing runtimes; a GPUDirect model
  checks network-link paths.
- TLS with PEM certificate/key files and a CA bundle verifies a CA-signed
  localhost server.
- NVML probes the local GPU name and PCI bus id.
- QoS `takeDeadline` rejects an empty wait with `DeadlineMissed`.
- A `fbzc`-generated FlatBuffers `Ping` schema used in a typed unary RPC
  round trip.
- Build-time `cpzc` and `protoc-gen-pbz` generated `Ping` schemas used in typed
  unary RPC round trips, a gRPC unary round trip over `netz`, and Parquet/Arrow
  IPC payload round trips via `boltha`.
- mDNS codec/multicast, SSDP, broker register/lookup/unregister, gossip
  convergence, registry metadata snapshot.
- DMA-BUF `SCM_RIGHTS` transfer, CUDA allocation/copy/handle and cross-process
  open via `execve`.
- MCAP record/replay and file persistence.

`docs/validation/2026-11-03-ipc-mvp/README.md` records the command output.

## Local RPC (partial)

`commz.rpc` layers a local service transport over three IPC topics
(`<service>/request`, `<service>/reply`, `<service>/control`):

- `Server` owns the three segments and dispatches method ids to handlers.
- `Client` publishes a `wire.RequestHeader` + payload loan and receives
  `wire.ReplyHeader` + payload samples. `call` is unary; `sendRequest` /
  `receiveReply` allow split-phase use; `receiveStreaming` consumes multiple
  replies until a final record.
- Cancel records travel on the control topic. The server drains them before
  dispatch and handlers may call `CallContext.checkCancelled()` between chunks.
- Deadlines are absolute epoch nanoseconds in the request header; expired
  requests are rejected by the server and clients return `DeadlineExceeded`.
- Methods may require a capability id; mismatches are rejected before dispatch.
- Payloads are validated according to `wire.Codec`: `raw`, Cap'n Proto flat
  messages (`cpz`), or FlatBuffers (`fbz`) before a handler sees them.
- `Server` and `Client` maintain a `cpz.rpc.State` that tracks call questions:
  `call` opens a question, a final reply resolves the answer, and `finish` +
  forget reclaims the id. Timeout/cancel paths abandon and forget the question.
- `schemas/ping.capnp` is compiled by `cpzc` at build time; `test/rpc_capnp.zig`
  encodes a typed `Ping` request, runs a unary RPC, and decodes the typed reply.
- `schemas/ping.proto` is compiled by `protoc-gen-pbz`; `test/rpc_pbz.zig`
  performs the same typed round trip with `codec = .protobuf`.
- `schemas/ping.fbs` is compiled by `fbzc`; `test/rpc_flatbuffers.zig` performs
  the same typed round trip with `codec = .flatbuffers`.
- `rpc.grpc` wraps `netz`'s HTTP/2+gRPC runtime: one unary call per connection,
  opaque protobuf payloads, typed decode by generated pbz code. Streaming, retry
  policy and full channel features are not exposed yet.
- `codec = .parquet` validates boltha Parquet payloads; `test/rpc_parquet.zig`
  carries a RecordBatch through unary RPC and decodes the reply batch.
- `codec = .arrow` fully decodes Arrow IPC streams and files through boltha's
  record-batch reader before dispatch; `test/rpc_arrow.zig` carries a boltha
  stream through unary RPC and rejects a truncated stream.

This is not yet a full Cap'n Proto RPC dispatcher: interface method dispatch is
still commz-owned, `cpz.rpc` wire-event decoding and capability
lifetimes/pipelining are absent, and RPC over `netz` is not wired.

## Cross-machine transport (partial)

`transport.tcp` is a bounded-frame adapter over `netz`/`zio`:

- `Server.init` uses `netz.runtime.listenTcp`; `accept` returns a heap-owned
  `Connection` with `std.Io` stream reader/writer buffers.
- `connect` uses `netz.stream.connect.ip` with an optional timeout.
- Frames carry an explicit `FrameHeader` (magic, version, kind, stream id, flags,
  payload length, sequence). Payloads are bounded by `max_frame_bytes` (1 MiB) and
  validated before allocation.
- `transport.http2` maps one commz frame to one POST request body and the
  response body, using `netz`'s HTTP/2 runtime; the server echoes the request
  stream id.
- `transport.tls` wraps `netz` TLS 1.2/1.3 streams. `create` uses the
  deterministic localhost test identity with a pinned P-256 key;
  `Server.createFromFiles` loads PEM cert/key files, and
  `Client.connectWithCa` verifies a CA-signed server through a PEM CA bundle
  with DNS hostname checks.
- `transport.http3` maps one commz frame to one HTTP/3 POST over QUIC and the
  response body, using `netz`'s handshake runtime with generated connection ids
  and keys (no certificate verification in the local adapter).
- `transport.webtransport` carries one commz frame per WebTransport datagram,
  bounded to 4 KiB; it uses `netz`'s WebTransport runtime with generated ids and
  keys (no certificate verification in the local adapter).
- TCP, HTTP/2, HTTP/3 and WebTransport frames optionally compress payloads
  >=256 bytes with `vort` LZ4 frames; the compressed flag is cleared on decode
  and `payload_len` is restored to the logical length.
- RDMA/DPDK return `available == false` and are not implemented.

## Discovery (partial)

- `discovery.registry.Registry` is the in-process name/metadata registry.
- `discovery.broker.Broker` serves a Unix-domain socket and stores registered
  segment descriptors, including the memfd. `lookup` returns the descriptor with
  `SCM_RIGHTS`, so the caller can attach the topic directly.
- `discovery.broker.Client` provides `registerTopic`, `lookup`, `unregister`,
  `heartbeat` and `shutdown`. Registration is rejected when the name already
  exists; unregister closes the stored descriptor.
- `Broker.runWithTtl`/`serveOnceWithTtl` purge entries whose last
  registration/heartbeat is older than the TTL and close their descriptors.
- `discovery.mdns` provides bounded mDNS announcement/query encoding, parsing
  with pointer-loop protection, a UDP socket wrapper, and `Responder`/`Browser`
  multicast query/announce loops with receive timeouts.
- `discovery.ssdp` provides bounded NOTIFY/M-SEARCH/200 OK encoding, parsing,
  UDP transport, and unicast/multicast responder/browser helpers.
- `discovery.gossip` exchanges bounded metadata over UDP and merges entries by
  name; two nodes converge in the tests. Gossip never carries segment descriptors.
- `discovery.persist` saves/loads registry metadata snapshots with a bounded
  binary format. Descriptors/fds are not persisted; a loaded snapshot is
  metadata-only and must be re-registered by a live owner.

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

## Recording (partial)

`commz.record` maps IPC samples to MCAP messages and back:

- `Recorder` registers an optional schema and a channel, then writes
  `log_time`/`publish_time` and the payload bytes for each taken sample.
- `finish()` returns the complete MCAP byte buffer; `saveToFile()` persists it.
- `Player` streams message records from a finished buffer with zero-copy payload
  views; `replay()` publishes them back into a topic.
- `diagnose()` summarizes message/channel counts, payload bytes, time range and
  per-channel sequence gaps.

There is no live recording daemon yet.

## Zenoh adapter subset (partial)

`commz.zenoh` is a local adapter subset, not the Zenoh wire protocol:

- `KeyExpr` supports literal segments, `*` (one segment) and `**` (recursive).
- `Session.put(key, payload)` maps a literal key to a `zn/<key>` commz topic.
- `Session.subscribe(pattern, callback)` registers a wildcard pattern;
  `Session.poll()` consumes queued samples and dispatches them to matching
  subscriptions.
- Keys are limited to 60 bytes so the derived topic name stays within 64 bytes.

There is no Zenoh protocol bridge, peer discovery, session/resource model or
network interoperability yet.

## ROS2 bridge (optional, partial)

`commz.ros` maps commz topic payloads to `std_msgs/msg/ByteMultiArray` through
`r2z`. It is built only when requested:

```sh
zig build test-ros -Dros=true
```

- `Bridge.publishRos` / `takeRosInto` publish and receive ByteMultiArray.
- `pumpRosToCommz` / `pumpCommzToRos` move one sample between ROS and a commz
  topic.
- `service_bridge.TriggerBridge` sends/serves `std_srvs/srv/Trigger` requests
  and returns the success flag/message.
- `action_bridge.FibonacciActionBridge` drives an
  `example_interfaces/action/Fibonacci` goal through r2z: goal acceptance,
  feedback, result request/response and terminal goal state. One goal is
  outstanding at a time.
- `mapQos` translates commz QoS history/depth/reliability/durability/liveliness
  and deadline/lifespan/lease durations to the r2z/RMW profile used by the
  bridge's publisher and subscription.
- The test clears `CYCLONEDDS_URI` because the host environment points it at a
  non-existent config file.
- Zenoh bridging, custom ROS message types, non-Fibonacci action types and
  non-Trigger service types are not implemented.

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
name and PCI bus id. `device.nccl`/`device.nvshmem` dynamically load vendor
libraries and report `RuntimeNotFound` when absent. `device.gpudirect` models
network-link RDMA paths and requires both CUDA IPC and `libibverbs` for
`available()`.

`device.cuda_ipc` dynamically loads `libcudart` and exposes device allocation,
host/device copies, `cudaIpcGetMemHandle` and `cudaIpcOpenMemHandle`/close.
Allocation, copies, handle generation and cross-process opening are tested on a
real GPU. The cross-process test launches `commz-cuda-ipc-child` with `execve`
because CUDA contexts cannot be used across `fork`. NVSHMEM/NCCL/GPUDirect and device
topology discovery are not implemented. NVLink/NVSwitch are physical interconnects; commz only plans to
adopt vendor APIs.

## Boundaries

Per `AGENTS.md`, `commz` does not implement media codecs, HTTP/QUIC/TLS codecs,
RTP/ICE, DDS/RTPS, or vendor NVLink/NVSHMEM/NCCL drivers. Those remain in sibling
repositories (`meridian`, `netz`, `horizon`, `r2z`, vendor adapters). The shared
memory region is a same-host trust boundary, not a security boundary; handles are
validated for memory safety, not against a malicious same-user peer.
