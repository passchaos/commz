# commz architecture

`commz` is a single-host communication layer. The mainline is deliberately
small: shared-memory topics, a Unix-domain control plane, minimal local RPC,
local discovery and host/device memory adapters. Cross-machine transport,
network discovery and vendor multi-node adapters are deferred and must not leak
into the default module graph.

## Layers

```text
application
    |
    +-- Middleware          facade over local IPC, DDS and ROS 2
    +-- local/participant   composition over shm + discovery
    +-- rpc/               request/reply over IPC topics
    +-- discovery/         in-process registry, UDS broker, filesystem registry
    +-- device/            DMA-BUF, CUDA IPC, topology, NVML
    |
    +-- core/{qos,types,service}   base descriptors
    +-- shm/               abi, segment, allocator, ring, topic
    +-- ipc/               control plane, wakeup, event
    |
    +-- platform           pid, clock, randomness, liveness
```

Dependency direction is downward:

- `shm` and `ipc` are the base. `shm/topic` may use `ipc/wakeup`; `ipc/control`
  uses only `abi` and `platform`.
- `discovery` may use `shm/topic` and `ipc/control`.
- `rpc` may use `core/service`, `core/qos`, `discovery` and `shm/topic`.
- `core/qos`, `core/types` and `core/service` are base descriptors.
  `local/participant` composes `shm` and `discovery`; it must not add
  cross-machine semantics.
- `device` is independent of the topic data plane. It exposes memory handles,
  not a transfer API.
- Deferred modules (`transport`, `ros`, `zenoh`, `record`, network discovery,
  NCCL/NVSHMEM/GPUDirect) are retained in the tree but are not exported by
  `src/root.zig` and not imported by `src/tests.zig`.

## Data plane

A topic is one fixed-layout shared-memory segment:

- `SegmentHeader` at offset 0, ring/subscriber/free-list/history regions, then
  fixed-stride blocks and the generation array.
- A handle is `{ segment_id, generation, offset, length }`. It is validated
  against the segment before any memory is touched.
- The queue owns one block reference per published sample. `take` transfers the
  reference and `release` drops it; the last reference bumps the generation and
  returns the block to the free list.
- Fast paths are selected at create time:
  - direct single-block handoff (`spsc`, one block, keep-all, block overflow),
  - compact cached SPSC ring (block-only, two handles per slot),
  - flat SPSC/MPMC free list (volatile topics),
  - inline payloads (up to 32 B),
  - fan-out subscriber slots (one ring per subscriber, membership epochs,
    in-flight detach guards, bounded history).
- `SegmentHeader.isValid` and `Segment.attach` revalidate the exact layout;
  `Segment.reclaim` resets a dead owner's segment and preserves the shared flag.

The ABI is native-endian and single-host. It contains no pointers, no
language-specific layout and no cross-machine wire format.

## Control plane and discovery

- `ipc/control` carries fixed-size versioned records over UDS `SOCK_STREAM`.
  A segment record carries one memfd and a generic `fd_offer` carries up to 8
  descriptors via `SCM_RIGHTS`. Records are reassembled across partial reads,
  sent nonblocking with `MSG_NOSIGNAL`/`SO_NOSIGPIPE` and a bounded `poll` wait
  on a full send buffer, and validated before any descriptor is handed out.
  The blocking receive fast path uses one `recvmsg`; `Reader` provides a
  nonblocking/poll path for multi-client servers, total deadlines, and
  deterministic cleanup of truncated descriptors. Linux abstract sockets are
  supported through `Server.initAbstract`/`connectAbstract`; stale path
  replacement checks that the path is a socket before unlinking it.
- `ipc/waitword` is the shared 32-bit wait/wake abstraction: Linux futex,
  macOS Darwin ulock, and a bounded sleep fallback for other platforms. Topics
  and events both use it.
- `ipc/event` and `ipc/shm/topic` can export their wake eventfd/pipe fds over
  UDS (`exportWakeFds`/`adoptWakeFds` or `attachWithWakeFds`); a cross-process
  `WaitSet` or blocking subscriber polls adopted wake fds, while shared
  objects without a passed wake fd fall back to bounded wait slices/futex.
- Segment records carry creator QoS so attached publishers use the same
  history/overflow/durability policy.
- `discovery/broker` is a local UDS broker that stores registered segment fds
  and metadata. Its poll event loop serves persistent client connections
  concurrently, keeps lookup/unregister O(1) through a name index, batches
  list replies, and retires partial records from slow clients. `BrokerSession`
  reuses one connection across operations. `discovery/fs_registry` is a
  daemonless alternative: metadata files plus named `shm_open` segments and
  pid-liveness reaping.
- `local/participant` composes topic ownership with either backend and
  unregisters on `deinit`/`destroyTopic`.

## RPC

- A service is two topics: `service/request` and `service/reply`.
- Requests carry a `wire.RequestHeader` in block metadata and a payload in the
  loan. Replies carry `wire.ReplyHeader` plus payload.
- Deadlines are absolute monotonic nanoseconds; expired requests are rejected
  server-side and clients return `DeadlineExceeded`.
- `service.Config.max_clients` above one makes the reply topic a fan-out topic,
  so every client receives every reply and filters by request id instead of
  stealing another client's reply.
- Each client accepts one in-flight reply-bearing request. Terminal replies and
  receive failures clear it. Finish a reserved request by sending it or calling
  RequestLoan.discard. The server supports reply chunks and fire-and-forget.

## Platforms

- Linux: `memfd_create`, futex wakeups, pidfd liveness, eventfd.
- macOS: `shm_open`, pipe-backed local wakeups, Darwin `__ulock_wait`/
  `__ulock_wake` cross-process wakeups, `kill(pid, 0)` liveness.
- Windows: handle-based mapping and named-pipe control plane are pending; the
  module returns `UnsupportedPlatform`.

## Structural debt

These are known and intentionally not hidden:

- `core/endpoint.zig` is a descriptor scaffold; it is not wired into the
  participant lifecycle.
- `ipc/event.zig` supports Linux futex and macOS Darwin ulock cross-process
  wakeups. Same-process wait-sets poll eventfd/pipe; shared wait-sets poll
  wake fds passed over UDS, otherwise they use bounded wait slices.
- The broker's poll event loop prioritizes concurrent/persistent clients;
  one-shot request latency is a few microseconds higher than the old blocking
  single-connection loop, while `BrokerSession` removes the per-request
  connect/accept cost for repeated operations.
- Fan-out currently uses per-subscriber queues. A broadcast ring with
  per-subscriber cursors is a possible performance experiment.
- MPMC free-list sharding is a possible performance experiment; batch APIs
  already amortize CAS operations.
- Network discovery files live under `src/discovery/` but are deferred; see
  `src/status.zig` for the authoritative list.

## Adding a module

1. Put platform code in an adapter under `ipc/`, `shm/` or `device/`; keep the
   core protocol/testable parts independent.
2. Add the module to `src/root.zig` and `src/tests.zig` only if it is mainline.
3. Update `src/status.zig` with the exact status and notes.
4. Add a bounded hostile-input test and, for wire parsers, a case in
   `test/fuzz.zig`.
5. Record benchmark/validation evidence under `docs/validation/` and link it
   from `README.md` or `bench/README.md`.

## Shared-memory upgrades

IPC attach requires the exact ABI major and minor declared by the segment.
Restart or retire the old creator and create a fresh segment when upgrading
across layout versions. Existing mappings own their references until released.
DDS/ROS 2 can keep exchanging data over RTPS while the local capability is
unavailable.
