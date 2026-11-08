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
    .{ .name = "shm/abi", .status = .implemented, .notes = "versioned fixed-layout segment/block/ring/handle ABI with validation, fan-out subscriber slots, late-joiner history, user headers and payload alignment" },
    .{ .name = "shm/segment", .status = .implemented, .notes = "memfd + mmap create/attach on Linux, shm_open + pipe wakeup on macOS, owner liveness, stale reclaim; Windows handle-based mapping pending" },
    .{ .name = "shm/allocator", .status = .implemented, .notes = "bounded free-list allocator with a compact SPSC free-list array for volatile topics, consumer-only hot-path push with producer-side occupancy clamp, a contiguous flat SPSC generation array (MPMC keeps per-block header generations to avoid false sharing), intrusive tagged ABA-safe list for MPMC, single-block direct handoff, batch alloc/release, reciprocal block indexing for exact (non-power-of-two) block sizes, refcount/generation, handle validation, optional statistics" },
    .{ .name = "shm/ring", .status = .implemented, .notes = "bounded Vyukov MPMC ring with 64-byte slots, inline payloads up to 32 B, reservation-based batch push/pop, CAS-free SPSC fast path, and a compact cached SPSC mode that packs two handles per slot" },
    .{ .name = "shm/topic", .status = .partial, .notes = "loan/publish/take/release, direct single-block handoff, compact SPSC free-list array with the push lock on the consumer-owned ring-tail line, compact cached SPSC ring (two handles per slot when no timestamp is consumed) with a fused pop/convert take path, fused block-only MPMC take, inline small-message path, batch publish/take/release, overflow policies, keep_last depth, best-effort degradation, timeout/deadline take with cross-process futex wakeup, local eventfd wakeup for same-process event loops, waiter-counted wake syscalls, lifespan expiry, transient-local latch, automatic/manual liveliness and deadline reporting, fan-out subscriber slots with per-subscriber rings, per-subscriber overflow, late-joiner history replay and dead-subscriber reaping, batched fan-out publish with one head store per subscriber, trusted and validated (per-loan checked) batch paths with direct reference-count initialization, fused non-flat batch loan allocation, application user headers and payload alignment; cross-process eventfd passing and zio adapter deferred" },
    .{ .name = "ipc/control", .status = .implemented, .notes = "UDS SOCK_STREAM control plane with SCM_RIGHTS, bounded versioned records, generic fd_offer (DMA-BUF/CUDA/eventfd) and SO_PEERCRED peer credentials" },
    .{ .name = "ipc/wakeup", .status = .implemented, .notes = "eventfd adapter with signal/drain/poll; local event loops, cross-process fd passing deferred" },
    .{ .name = "core/participant", .status = .partial, .notes = "local topic ownership, broker-backed createOrOpenTopic with race retry, heartbeat and deinit unregister; no cross-process participant registry yet" },
    .{ .name = "core/qos", .status = .partial, .notes = "policy values, overflow, history depth, best-effort, lifespan, transient-local durability, deadline-missed take, automatic publish liveliness + manual heartbeat/lease expiry; no background liveliness timers" },
    .{ .name = "discovery/local", .status = .partial, .notes = "local registry + UDS broker with fd transfer/heartbeat/TTL purge + durable metadata snapshots + list/openSubscriber auto-connect + daemonless filesystem registry with named shm_open segments and pid-liveness reaping; commz-cli/commz-broker tools; network discovery deferred" },
    .{ .name = "rpc", .status = .partial, .notes = "local request/reply + deadline + spin-wait + zero-copy request loan and reply view + direct reply loan (loanFinal) + streaming chunks + fire-and-forget + broker-backed and filesystem-registry Server.open/Client.open, multi-server work sharing + raw/capnp/flatbuffers payload validation; capability/pipelining and protobuf/parquet/arrow/gRPC deferred" },
    .{ .name = "device", .status = .partial, .notes = "DMA-BUF + CUDA alloc/copy/IPC/cross-process + synthetic topology + NVML GPU probe; NCCL/NVSHMEM/GPUDirect deferred" },
    .{ .name = "transport", .status = .deferred, .notes = "TCP/TLS/HTTP2/3/WebTransport over netz+vort+vail; source retained, not built" },
    .{ .name = "ros", .status = .deferred, .notes = "optional r2z ByteMultiArray/Trigger/Fibonacci bridges; source retained, not built" },
    .{ .name = "zenoh", .status = .deferred, .notes = "local key-expression adapter subset; source retained, not built" },
    .{ .name = "record", .status = .deferred, .notes = "MCAP recording/replay/diagnostics via mcap; source retained, not built" },
    .{ .name = "discovery/network", .status = .deferred, .notes = "mDNS/SSDP/UDP gossip; source retained, not built" },
    .{ .name = "rpc/advanced", .status = .deferred, .notes = "streaming/cancel/capability/pipelining, protobuf/parquet/arrow codecs and gRPC; source retained, not built" },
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
    try std.testing.expectEqual(Status.implemented, find("shm/abi").?.status);
    try std.testing.expectEqual(Status.partial, find("rpc").?.status);
    try std.testing.expectEqual(Status.deferred, find("transport").?.status);
}
