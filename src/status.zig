//! Module implementation status. This file is the single source of truth for
//! what is implemented, partial, scaffolded or deferred; documentation must not
//! claim more.

const std = @import("std");

pub const Status = enum {
    scaffolded,
    partial,
    implemented,
    /// Source may be retained in the tree, but the module is not exported,
    /// not built by default and not part of the mainline test graph.
    deferred,
};

pub const ModuleStatus = struct {
    name: []const u8,
    status: Status,
    notes: []const u8,
};

pub const modules = [_]ModuleStatus{
    .{ .name = "ipc/shm/abi", .status = .implemented, .notes = "versioned fixed-layout segment/block/ring/handle ABI with validation, fan-out subscriber slots, membership epochs, persisted subscriber overflow, late-joiner history, user headers and payload alignment" },
    .{ .name = "ipc/shm/segment", .status = .implemented, .notes = "memfd + mmap create/attach on Linux, shm_open + pipe/ulock wakeup on macOS, pidfd/kill owner liveness, stale reclaim preserving shared state and clearing a crashed latch lock, exact layout revalidation; Windows handle-based mapping pending" },
    .{ .name = "ipc/shm/allocator", .status = .implemented, .notes = "bounded free-list allocator with a compact SPSC free-list array for volatile topics, consumer-only hot-path push with producer-side occupancy clamp, a contiguous flat SPSC generation array (MPMC keeps per-block header generations to avoid false sharing), intrusive tagged ABA-safe list for MPMC, single-block direct handoff, batch alloc/release, reciprocal block indexing for exact (non-power-of-two) block sizes, refcount/generation, handle validation, optional statistics" },
    .{ .name = "ipc/shm/ring", .status = .implemented, .notes = "bounded Vyukov MPMC ring with 64-byte slots, inline payloads up to 32 B, reservation-based batch push/pop, CAS-free SPSC fast path, and a compact cached SPSC mode that packs two handles per slot" },
    .{ .name = "ipc/shm/topic", .status = .partial, .notes = "loan/publish/take/release, direct single-block handoff, compact SPSC free-list array with the push lock on the consumer-owned ring-tail line, compact cached SPSC ring (two handles per slot when no timestamp is consumed) with a fused pop/convert take path, fused block-only MPMC take, inline small-message path, batch publish/take/release, overflow policies, keep_last depth, best-effort degradation, timeout/deadline take with cross-process futex wakeup on Linux and Darwin ulock wakeup on macOS, local eventfd/pipe wakeup for same-process event loops, cross-process topic wake fds passed over UDS via exportWakeFds/attachWithWakeFds, waiter-counted wake syscalls, lifespan expiry, transient-local latch, automatic/manual liveliness and deadline reporting, fan-out subscriber slots with per-subscriber rings, persisted per-subscriber overflow, membership epochs and in-flight detach guards, late-joiner history replay and dead-subscriber reaping, batched fan-out publish with one head store per subscriber, trusted and validated (per-loan checked) batch paths with direct reference-count initialization, fused non-flat batch loan allocation, application user headers and payload alignment; automatic broker wake-fd propagation and zio adapter deferred" },
    .{ .name = "ipc/control", .status = .implemented, .notes = "UDS SOCK_STREAM control plane with SCM_RIGHTS (up to 8 descriptors per fd_offer), bounded versioned records, split-record reassembly, blocking fast path plus poll-driven Reader with total deadlines, batch send, Linux abstract sockets, stale-path socket-type check, generic fd_offer (DMA-BUF/CUDA/eventfd), QoS propagation and SO_PEERCRED peer credentials" },
    .{ .name = "ipc/wakeup", .status = .implemented, .notes = "eventfd/pipe adapter with signal/drain/poll; wake descriptors can be exported/adopted over UDS SCM_RIGHTS for cross-process poll" },
    .{ .name = "ipc/event", .status = .partial, .notes = "event IDs, notifier/listener and wait-set with Linux futex and macOS Darwin ulock cross-process wakeups; same-process wait-sets poll eventfd/pipe, shared events with UDS-passed wake fds poll those fds, other shared wait-sets use bounded wait slices" },
    .{ .name = "local/participant", .status = .partial, .notes = "local topic ownership, broker/filesystem-registry createOrOpenTopic with race retry, heartbeat and deinit/destroy unregister; no cross-process participant registry yet" },
    .{ .name = "ipc/core/endpoint", .status = .scaffolded, .notes = "endpoint descriptor and reader/writer classification only; not wired into the participant lifecycle" },
    .{ .name = "ipc/core/service", .status = .partial, .notes = "canonical service/method/config descriptors shared by commz.rpc; local request/reply transport lives in rpc/local.zig" },
    .{ .name = "ipc/core/qos", .status = .partial, .notes = "policy values, overflow, history depth, best-effort, lifespan, transient-local durability, deadline-missed take, automatic publish liveliness + manual heartbeat/lease expiry; no background liveliness timers" },
    .{ .name = "discovery/local", .status = .partial, .notes = "local registry + UDS broker with poll event loop (persistent sessions, O(1) name index, batched list replies, slow-client isolation) + fd transfer/heartbeat/TTL purge + durable metadata snapshots + list/openSubscriber auto-connect + daemonless filesystem registry with named shm_open segments, pid-liveness reaping and CLI listing; commz-cli/commz-broker tools; network discovery deferred" },
    .{ .name = "rpc", .status = .partial, .notes = "local request/reply + deadline + spin-wait + zero-copy request loan and reply view + direct reply loan (loanFinal) + streaming chunks + fire-and-forget + broker-backed and filesystem-registry Server.open/Client.open, multi-server work sharing, fan-out reply topic for multiple clients + raw/capnp/payload validation; capability/pipelining and protobuf/parquet/arrow/gRPC deferred" },
    .{ .name = "device", .status = .partial, .notes = "DMA-BUF + CUDA alloc/copy/IPC/cross-process + synthetic topology + NVML GPU probe; NCCL/NVSHMEM/GPUDirect deferred" },
    .{ .name = "dds", .status = .partial, .notes = "packages/ddsz RTPS/DDS protocol implementation with ROS 2 interop; same-host user data can take a packages/ipc shared-memory fast path when both peers enable Config.local_ipc" },
    .{ .name = "ros2", .status = .implemented, .notes = "packages/ros2-client: context/node, typed pub/sub, services, actions, parameters, graph discovery, /clock, rosout and .msg codegen" },
    .{ .name = "middleware", .status = .partial, .notes = "unified backend-selecting facade over ipc/dds/ros2 with raw and ddsz-CDR typed topics, independent endpoints and batch progress" },
    .{ .name = "transport", .status = .deferred, .notes = "TCP/TLS/HTTP2/3/WebTransport over netz+vort+vail; source retained, not built" },
    .{ .name = "ros", .status = .deferred, .notes = "optional r2z ByteMultiArray/Trigger/Fibonacci bridges; source retained, not built" },
    .{ .name = "zenoh", .status = .deferred, .notes = "local key-expression adapter subset; source retained, not built" },
    .{ .name = "record", .status = .deferred, .notes = "MCAP recording/replay/diagnostics via mcap; source retained, not built" },
    .{ .name = "discovery/network", .status = .deferred, .notes = "mDNS/SSDP/UDP gossip; source retained, not built" },
    .{ .name = "rpc/advanced", .status = .deferred, .notes = "cancel/capability/pipelining, flatbuffers/protobuf/parquet/arrow codecs and gRPC; source retained, not built" },
};

pub fn find(name: []const u8) ?ModuleStatus {
    for (modules) |module| {
        if (std.mem.eql(u8, module.name, name)) return module;
    }
    return null;
}

test "status: no module overclaims implementation" {
    for (modules) |module| {
        try std.testing.expect(module.notes.len > 0);
        if (module.status == .implemented) {
            try std.testing.expect(!std.mem.eql(u8, module.name, "rpc"));
        }
    }
    try std.testing.expectEqual(Status.implemented, find("ipc/shm/abi").?.status);
    try std.testing.expectEqual(Status.partial, find("rpc").?.status);
    try std.testing.expectEqual(Status.deferred, find("transport").?.status);
}
