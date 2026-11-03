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
| `shm/topic` | partial | loan/publish/take/release, drop-newest/drop-oldest/block overflow, polling timeout take, lifespan expiry; no eventfd/zio wakeup |
| `ipc/control` | implemented | Unix-domain control plane with `SCM_RIGHTS`, versioned records, descriptor-leak resistance |
| `core/participant` | partial | Local topic ownership only |
| `core/qos` | partial | Policy values, overflow and lifespan-on-take implemented; deadline/liveliness not enforced yet |
| `discovery/registry` | partial | Local in-process registry; no mDNS/SSDP/broker/gossip |
| `rpc` | scaffolded | Types only; no transport |
| `transport` | scaffolded | Backend enum only; no `netz` integration |
| `device` | scaffolded | Memory-domain types only; no DMA-BUF/CUDA adapter |
| `ros`, `zenoh`, `record` | scaffolded | No `r2z` bridge, Zenoh adapter or MCAP recording |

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

The current gate covers 47 tests: ABI layout and hostile configuration, allocator
exhaustion/stale handles/foreign handles, ring FIFO/full/empty/wrap, all three
overflow policies, forged ring entries, polling timeout take, lifespan expiry,
control-record validation, `SCM_RIGHTS` transfer, forked-child attach,
cross-process publish/take, a four-producer MPMC fork stress test, crashed-owner
reclaim, UDS server/client transfer, live/stale socket path handling,
descriptor-count hostile records, and fd-leak checks.

`docs/validation/2026-11-03-ipc-mvp/README.md` records the command output.

## Boundaries

Per `AGENTS.md`, `commz` does not implement media codecs, HTTP/QUIC/TLS codecs,
RTP/ICE, DDS/RTPS, or vendor NVLink/NVSHMEM/NCCL drivers. Those remain in sibling
repositories (`meridian`, `netz`, `horizon`, `r2z`, vendor adapters). The shared
memory region is a same-host trust boundary, not a security boundary; handles are
validated for memory safety, not against a malicious same-user peer.
