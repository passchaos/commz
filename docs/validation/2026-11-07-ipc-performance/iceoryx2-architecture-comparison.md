# commz vs iceoryx2: IPC implementation comparison

Date: 2026-11-08. commz state: this tree. iceoryx2 reference:
`/home/passchaos/Work/iceoryx2` at `69973dd2d`.

This document compares the two IPC implementations at the architecture and hot-path
level. The measured latency/throughput numbers are in
`iceoryx2-fair-comparison.md`; this file explains **why** the numbers look the way
they do and where each design is stronger.

## 1. Executive summary

- **commz** is a topic-centric, fixed-shape data plane: one `memfd` segment per
  topic, a bounded block arena, a lock-free SPSC/MPMC ring, explicit
  `loan/publish/take/release`, an optional UDS discovery broker, and a minimal
  RPC layer. The hot path is specialized for one publisher/one subscriber (with
  fan-out and MPMC variants) and for batched throughput.
- **iceoryx2** is a service-centric, general IPC framework: per-service shared
  memory, a pool allocator, per-connection submission/completion queues,
  filesystem-based service discovery, dynamic ports, monitoring/dead-node
  cleanup, and pub/sub, request-response, event and blackboard patterns. It has
  no central daemon (no RouDi).
- **Performance:** commz wins the measured 1:1 data plane (latency, throughput,
  CPU per message) and fan-out batch throughput. iceoryx2 wins feature breadth,
  dynamic service lifecycle, monitoring, language bindings and platform
  coverage.
- **The difference is a trade-off, not an implementation defect:** iceoryx2 does
  more work per message to support general n:m connections, safe overflow,
  backpressure, borrow accounting and service semantics; commz strips those
  down to the fixed-shape fast path.

## 2. Architecture at a glance

| Dimension | commz | iceoryx2 |
| --- | --- | --- |
| Unit of coordination | topic | service |
| Data plane | per-topic `memfd` + `mmap(MAP_SHARED)` | per-service shared memory segments + pool allocator |
| Control plane | UDS `SOCK_STREAM` + `SCM_RIGHTS`, fixed records | filesystem static storage + shared-memory dynamic config |
| Discovery | explicit fd offer/attach; optional UDS broker by name | `create/open_or_create/open` by service name; automatic port connect |
| Central daemon | none | none (RouDi removed in v2) |
| Queue | one ring per topic (or one per fan-out subscriber) | one channel/queue per publisher-subscriber connection |
| Allocation | fixed-stride blocks + compact free list | bucket pool allocator + chunk refcounts |
| Lifetime guard | block generation + refcount | chunk refcount + used-chunk list + borrow counter |
| Wakeup | eventfd (local) / futex (shared) | event channels / listener-notifier |
| RPC | minimal request/reply over topics | first-class request-response with streaming |
| Patterns | pub/sub, fan-out, event, minimal RPC | pub/sub, request-response, event, blackboard |
| Platforms | Linux, macOS (compile-checked) | Linux, macOS, Windows, FreeBSD, QNX, ... |

## 3. Data plane: commz

### 3.1 Segment layout

```
SegmentHeader (448 B)
SubscriberSlot[max_subscribers]      (fan-out only)
RingSlot[capacity] per subscriber    (64 B each)
FreeSlot / packed free entries
BlockHeader + user header + payload  (fixed stride)
u32 generation array                 (flat SPSC)
MessageHandle[history_depth]         (optional)
```

Everything is explicit ABI: fixed offsets, fixed widths, no host pointers. A
handle is `{segment_id, generation, offset, length}` and is validated for
segment, range, alignment, length and generation before any memory is touched.

### 3.2 Allocation and free list

- Fixed-stride blocks; the allocator never fragments.
- **SPSC flat free list**: a packed `(generation: u32, block_index: u32)` u64
  moves through an SPSC entry ring. Allocation pops entries; release bumps the
  contiguous generation array and pushes the packed entry. No intrusive list
  traversal and no per-block free-list CAS.
- **MPMC**: a Vyukov free-slot ring with per-slot sequence numbers; a batch
  reserves a run with one head/tail CAS.
- **Direct handoff**: a single-block SPSC topic bypasses the ring entirely; the
  block state is the queue, so publish/take are one release store each.
- Refcount is only used when a block can be retained (fan-out, transient-local);
  the fixed SPSC path uses a single reference and skips the refcount RMW.

### 3.3 Ring

- 64-byte slots; MPMC uses Vyukov sequence words.
- **Cached SPSC ring**: the producer caches the consumer tail and the consumer
  caches the producer head, so a steady-state operation does not load the peer
  index and slots need no sequence word.
- **Compact ring**: two 24-byte handles per 64-byte slot; the logical capacity
  doubles. A publish writes one handle and one head store; a take reads one
  handle and one tail store.
- Batch push/pop reserves a run with one head/tail store.

### 3.4 Publish/take/release

For the compact SPSC path (the measured 240-246 ns ring):

1. `Publisher.publish`: check state/length; mark the block published; write the
   handle into the compact slot; store the ring head; check waiters for wakeup.
2. `Subscriber.take`: pop the handle; validate segment/range/alignment/generation;
   return a payload view.
3. `Received.release`: bump the block generation; push the packed free entry;
   one free-list CAS (the lock is on the consumer-owned cache line).

There is no per-sample borrow counter, no per-connection completion queue, and
no sender-side used-chunk list.

### 3.5 Fan-out

- Each subscriber owns a slot with its own ring (compact SPSC when the overflow
  policy allows it).
- The publisher pushes each sample into every active subscriber ring.
- References are pre-retained before any subscriber can see the sample, so a
  fast subscriber cannot free the block while delivery is still in progress.
- Batch publish writes a whole batch per subscriber with one head store.
- Late joiners replay a bounded history ring; dead subscribers are reclaimed by
  pid liveness or a TTL.

### 3.6 Batch APIs

`loanBatch`/`loanBatchSized`/`publishBatch`/`publishBatchTrusted` and
`takeBatch`/`releaseBatch` merge free-list pops, ring head/tail updates and
free-list pushes. The throughput benchmark uses these to reach ~137 M msg/s
in-process and ~80-138 M msg/s cross-process (64 B, batch 64).

## 4. Data plane: iceoryx2

### 4.1 Service storage

A service owns:

- static config (service name/hash, messaging pattern, type details, attributes,
  max publishers/subscribers/nodes, history/buffer settings),
- dynamic config in shared memory (port/node registration and state),
- data segment(s) with a pool allocator.

The first participant creates the service; others open it. There is no central
allocator; each service's pool is the allocator.

### 4.2 Zero-copy connection

Each publisher-subscriber connection has a `Channel` with:

- a **submission queue** (`SafelyOverflowingIndexQueue`) for sample pointers,
- a **completion queue** (`IndexQueue`) for returned sample pointers,
- a **used-chunk list** (array of `AtomicBool`) marking chunks currently in the
  queue,
- per-channel segment details and a receiver-local borrow counter.

The hot path (from `iceoryx2-cal/src/zero_copy_connection/common.rs`):

- `Sender.try_send`:
  1. If safe overflow is off, check `submission_queue.is_full()`.
  2. Store the sample size.
  3. `used_chunk_list.insert(index)` — an atomic flag operation.
  4. `submission_queue.push(pointer)`.
  5. On overflow, pop the oldest pointer and `used_chunk_list.remove(index)`.
- `Receiver.receive`:
  1. Check the borrow counter against `max_borrowed_samples`.
  2. `submission_queue.pop()`.
  3. Increment the borrow counter.
- `Receiver.release`:
  1. `completion_queue.push(pointer)`.
  2. Decrement the borrow counter.
- The sender's allocator drains the completion queue and releases the chunk
  through the pool allocator; the pool keeps an `AtomicU32` refcount per chunk
  and returns the bucket when it reaches zero.

So a single message traverses two index queues plus an atomic used-chunk flag
and a chunk refcount, even in the same-process `ipc` service. That is the price
of general per-connection buffering, safe overflow and backpressure.

### 4.3 Fan-out

Fan-out is per connection: the publisher sends the sample pointer into each
subscriber channel's submission queue. Each subscriber has its own buffer,
history and overflow policy. There is no shared ring; the publisher iterates
connections.

## 5. Per-message operation comparison

| Operation | commz compact SPSC | iceoryx2 channel |
| --- | --- | --- |
| Publication signal | 1 ring head store | submission queue push (head/tail) |
| Take | 1 ring tail store + handle load | submission queue pop (head/tail) |
| Free/return | 1 generation store + 1 free-list CAS | completion queue push + pool refcount |
| Per-sample refcount | none on the single-ref path | `AtomicU32` fetch_add/fetch_sub |
| Used-chunk tracking | none | `AtomicBool` insert/remove per send |
| Borrow accounting | none | receiver-local borrow counter |
| Generation guard | contiguous `u32` array (flat SPSC) | none (chunk refcount/used list) |
| Batch | loan/publish/take/release batch | per-sample API |

This table is the main explanation for the measured 1:1 gap: commz performs
fewer shared-memory atomics and fewer queue traversals per message.

## 6. Control plane, discovery and lifecycle

### commz

- UDS `SOCK_STREAM` with fixed, versioned `ControlMessage` records and
  `SCM_RIGHTS` descriptor passing.
- A segment is offered explicitly; the peer attaches by fd. A generic `fd_offer`
  carries DMA-BUF/CUDA/eventfd descriptors with a name and kind.
- The UDS broker is optional: `registerTopic`/`lookup`/`list`/`openSubscriber`
  provide name-based discovery, but the data plane never goes through the
  broker.
- `SO_PEERCRED` exposes peer pid/uid/gid; the caller enforces policy.
- Owner pid/pidfd, segment generation, `reclaim`/`reclaimIfStale`, dead
  subscriber reaping and broker TTL purge cover crash cleanup.

### iceoryx2

- Static config in filesystem-backed static storage; dynamic config in shared
  memory; service creation uses a service tag and a state machine
  (`HangsInCreation`, `Corrupted`, `VersionMismatch`, ...).
- `open` waits for the dynamic config to be initialized; `cleanup_dead_nodes_on_open`
  removes stale resources of dead nodes.
- Node monitoring tokens and `Node::try_cleanup_dead_nodes` /
  `blocking_cleanup_dead_nodes` provide distributed dead-node cleanup.
- No daemon: each participant reads/writes the service's shared state directly.

### Similarity and difference

Both avoid a RouDi-style central daemon. iceoryx2 pushes discovery and
coordination into the service itself (filesystem + shared memory), which makes
it automatic but heavier at startup. commz keeps discovery explicit (fd
passing, optional broker), which is lighter and more predictable but requires
the application to connect the peers.

## 7. Memory and ABI

- **commz**: one memfd per topic; fixed 448-byte header; fixed block stride;
  explicit padding and alignment; no host pointers; generation array; user
  header and payload alignment; exact block sizes are division-free via a
  reciprocal index. A topic can be as small as one page.
- **iceoryx2**: per-service static/dynamic storage and data segments; pool
  allocator with bucket sizes; relocatable containers; chunk headers; type
  definitions; user headers and alignment; flatbuffer schema support. More
  metadata and more general, but a heavier service footprint.

## 8. QoS and messaging patterns

| Capability | commz | iceoryx2 |
| --- | --- | --- |
| Reliability | reliable / best-effort | backpressure strategy |
| History | keep_all / keep_last + depth | history size |
| Subscriber buffer | per-subscriber ring capacity | subscriber_max_buffer_size |
| Safe overflow | drop_newest / drop_oldest / block | enable_safe_overflow |
| Deadline | yes (pub/sub take + RPC) | event pattern deadline |
| Lifespan | yes | no pub/sub equivalent |
| Liveliness | automatic / manual + lease | node monitoring |
| Max loaned/borrowed | implicit block count | explicit max loaned/borrowed |
| Patterns | pub/sub, fan-out, event, minimal RPC | pub/sub, request-response (streaming), event, blackboard; pipeline planned |

commz has more pub/sub policy names (deadline/lifespan/liveliness) but less
mature negotiation/enforcement (no per-subscriber buffer request, no background
liveliness timers). iceoryx2 has richer per-connection buffering and
backpressure, but its pub/sub QoS does not include deadline/lifespan.

## 9. Failure handling

- **commz**: owner pid/pidfd, segment generation, `reclaim`/`reclaimIfStale`,
  dead subscriber reaping (pid + TTL), broker TTL purge, `SO_PEERCRED`. Cleanup
  is manual/CLI-driven or per-topic.
- **iceoryx2**: node monitoring tokens, `NodeState`, `try_cleanup_dead_nodes`,
  `blocking_cleanup_dead_nodes`, `cleanup_dead_nodes_on_open`, service state
  machine and stale resource cleanup. Cleanup is distributed and largely
  automatic.

iceoryx2 is more mature here; commz has the primitives but not the same
automatic distributed cleanup loop.

## 10. Measured performance (same host)

From `iceoryx2-fair-comparison.md` (5 rounds, 64 B/4 KiB, total-loop timing):

| Shape | commz | iceoryx2 |
| --- | --- | --- |
| 1:1 ring, one-way | 240-246 ns | ipc 295-309 ns; local 270-280 ns; threadsafe 323-340 ns |
| 1:1 direct handoff | 68-90 ns | no equivalent |
| Cross-process ring | 244-255 ns | 350-363 ns (custom harness) |
| RPC 64 B, zero-copy loan | 165 ns | 400 ns (zero-size request) |
| RPC 64 B, ring | 346 ns | 400 ns |
| Single-sample cross-process throughput | 13.8 M/s | 2.54-2.70 M/s |
| Batched in-process throughput | up to 137 M/s | per-sample API |
| CPU per delivered message | 483 ns | 632 ns |
| Fan-out publish-to-all p50, 2/4 subscribers | 543/692 ns | publisher-side 352/464 ns with non-receiving subscribers (not comparable to full delivery) |
| Fan-out delivered throughput, 2/4 subscribers | 19.8/16.6 M published/s (batch 64, trusted); 19.7/14.5 M validated | not measured in the same shape |

Caveats: shared `powersave` host, different benchmark shapes, iceoryx2 `ipc`
runs both participants in one process, commz's cross-process numbers use a real
fork/exec harness. The ratios are stable; absolute values move 10-20%.

## 11. Strengths and weaknesses

### commz

Strengths:

- Lowest measured 1:1 latency and CPU per message; highest single-sample and
  batched throughput.
- Direct single-block handoff, compact cached SPSC ring, flat free list,
  division-free exact block sizes.
- Batch APIs (`loanBatch`/`publishBatch`/`takeBatch`/`releaseBatch`).
- Per-topic `memfd` lifecycle is very light; no daemon.
- Device memory: DMA-BUF, CUDA IPC, topology, NVML.
- Explicit, auditable ABI; generic fd offer and peer credentials.
- Zig-native, small dependency surface.

Weaknesses:

- Topic-centric, not a full service model; no dynamic port graph, attributes or
  domains.
- Discovery is explicit (fd passing/broker), not automatic by service name.
- No blackboard/pipeline; RPC lacks capability/pipelining; streaming is basic.
- Monitoring/dead-node cleanup is less automatic than iceoryx2.
- No per-service ACL, typed payload generic API, C/C++/Python bindings.
- Windows not yet supported; macOS compile-checked only.
- Per-subscriber buffer sizing is fixed to the ring capacity.

### iceoryx2

Strengths:

- Full service-oriented architecture without a daemon; automatic
  `create/open_or_create/open`, dynamic ports, n:m connections.
- Rich QoS: history, subscriber buffer, safe overflow, backpressure, max
  loaned/borrowed samples.
- Pub/sub, request-response with streaming, event, blackboard; pipeline planned.
- Monitoring, dead-node cleanup, stale resource cleanup, service attributes,
  domains, CLI.
- Language bindings (Rust/C/C++/Python) and broad platform support.
- Mature test/CI/ecosystem.

Weaknesses:

- More work per message: submission/completion queues, used-chunk list, chunk
  refcount, borrow counter; higher 1:1 latency and CPU.
- Heavier service setup/discovery (filesystem static storage, dynamic config,
  service tag, creation timeout).
- No device-memory abstraction comparable to commz's DMA-BUF/CUDA/NVML.
- Pub/sub QoS lacks deadline/lifespan/liveliness.
- Per-service pool sizing; no batch API; no direct single-block handoff.
- More complex to reason about and deploy for a fixed 1:1 use case.

## 12. Why commz wins the 1:1 path

The measured gap is explained by the operation table in section 5:

- commz's fixed SPSC path has one ring head/tail store, one generation store and
  one free-list CAS per message; no used-chunk list, no completion queue, no
  per-sample refcount, no borrow counter.
- iceoryx2's general channel has a submission queue push/pop, a completion
  queue push, an atomic used-chunk flag insert/remove, and a chunk refcount
  update per message; its generality (safe overflow, backpressure, per-
  connection buffering, dynamic ports) requires those operations.
- commz's direct handoff removes the ring entirely for the single-block case;
  iceoryx2 has no equivalent specialized path.
- commz's batch APIs amortize ring/free-list updates; iceoryx2's API is
  per-sample.

## 12.1 Dynamic multi-process path in commz (implemented)

commz now has a broker-backed dynamic path that covers the most common
iceoryx2-style workflow without changing the hot data plane:

- `Participant` accepts a `broker_path`; `createOrOpenTopic(name, config)`
  attaches an existing broker-registered topic or creates and registers a new
  one. If two processes race, the loser retries the lookup after
  `AlreadyRegistered` and attaches the winner's segment.
- `Participant.heartbeat()` refreshes broker TTLs; `deinit` unregisters only
  the topics this participant created (attached topics belong to their
  creator).
- RPC has `Server.register(broker_path)`, `Server.open(...)` and
  `Client.open(service_name, broker_path, options)`. A service created with
  `spsc = false` can be opened by multiple servers; requests are work-shared on
  the MPMC request topic and replies are filtered by the randomized request id
  on the client side.
- Tests cover a shared fan-out topic opened by two participants and a
  two-server/two-client RPC service opened through the broker.

The data plane is unchanged: the dynamic path adds discovery/lifecycle on the
control plane; the measured 1:1 and fan-out hot paths are the same.

A daemonless variant is also available: `Participant` accepts a
`registry_dir`, and `discovery/fs_registry.zig` stores a small metadata file
per topic and creates a named POSIX shared-memory segment (`shm_open`).
Peers read the metadata and attach the named segment directly; creation uses a
temporary file plus hard-link for atomic claim, and `reap` removes entries
whose owner pid is dead. This removes the broker process from the dynamic
path. The cross-process test forks a child that opens the named topic without
a broker, subscribes, and receives a published sample.

RPC has the same daemonless option: `Server.createWithRegistry` /
`Server.openWithRegistry` / `Client.openWithRegistry` use the filesystem
registry and named request/reply segments. A service created with
`spsc = false` can be opened by multiple servers; a forked client test opens
the service by name, calls, and receives the reply without a broker.

## 13. What commz should learn, and what it should not copy

Learn:

- Automatic service discovery/connect by name (while keeping fd passing as the
  low-level path).
- Distributed node monitoring and dead-node cleanup.
- Per-service permissions/attributes/domains.
- Typed payload/user headers/alignment (partially done).
- Blackboard/streaming RPC and multiple server attach.
- Cross-language bindings and Windows support.

Do not copy blindly:

- The per-sample used-chunk list/completion queue/borrow counter on the fixed
  SPSC path; that is exactly the overhead commz avoids.
- A global service model that forces every message through per-connection
  bookkeeping; keep the specialized fast path and add generality on separate
  paths.

Keep:

- Direct handoff, compact cached SPSC ring, flat free list, batch APIs,
  per-topic memfd lifecycle, explicit ABI, device memory.

## 14. Conclusion

commz and iceoryx2 occupy different points in the design space:

- **commz** is a specialized single-host zero-copy data plane with a lightweight
  control plane, optimized for fixed-shape 1:1 latency, fan-out and batched
  throughput.
- **iceoryx2** is a general service-oriented IPC framework with a decentralized
  control plane, optimized for dynamic service lifecycle, n:m topologies,
  rich QoS, monitoring and ecosystem breadth.

commz is faster on the measured 1:1 and batch data plane; iceoryx2 is stronger
on service management, monitoring, patterns and portability. The right choice
depends on whether the workload is a fixed high-performance pipeline (commz) or
a dynamic multi-service system (iceoryx2). The ideal future for commz is to keep
its fast path specialized while selectively adopting iceoryx2's service/
monitoring/permission model on the control plane.
