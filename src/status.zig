//! Module implementation status. This file is the single source of truth for
//! what is implemented versus scaffolded; documentation must not claim more.

const std = @import("std");

pub const Status = enum {
    scaffolded,
    partial,
    implemented,
};

pub const ModuleStatus = struct {
    name: []const u8,
    status: Status,
    notes: []const u8,
};

pub const modules = [_]ModuleStatus{
    .{ .name = "shm/abi", .status = .implemented, .notes = "versioned fixed-layout segment/block/ring/handle ABI with validation" },
    .{ .name = "shm/segment", .status = .implemented, .notes = "memfd + mmap create/attach, owner liveness, stale reclaim" },
    .{ .name = "shm/allocator", .status = .implemented, .notes = "bounded free-list allocator, refcount/generation, handle validation" },
    .{ .name = "shm/ring", .status = .implemented, .notes = "bounded Vyukov MPMC ring" },
    .{ .name = "shm/topic", .status = .partial, .notes = "loan/publish/take/release, overflow policies, keep_last depth, best-effort degradation, timeout/deadline take with cross-process futex wakeup, lifespan expiry, transient-local latch, automatic/manual liveliness and deadline reporting; no zio event-source adapter" },
    .{ .name = "ipc/control", .status = .implemented, .notes = "UDS control plane with SCM_RIGHTS and bounded versioned records" },
    .{ .name = "core/participant", .status = .partial, .notes = "local topic ownership only; no cross-process participant discovery yet" },
    .{ .name = "core/qos", .status = .partial, .notes = "policy values, overflow, history depth, best-effort, lifespan, transient-local durability, deadline-missed take, automatic publish liveliness + manual heartbeat/lease expiry; no background liveliness timers" },
    .{ .name = "discovery", .status = .partial, .notes = "local registry + UDS broker with fd transfer/heartbeat/TTL purge + mDNS/SSDP + UDP gossip + durable metadata snapshots; no broker descriptor persistence" },
    .{ .name = "rpc", .status = .partial, .notes = "local request/reply, streaming, cancel, deadline, capability, raw/capnp/flatbuffers/protobuf/parquet/arrow IPC validation with full Arrow record-batch decode, cpz.rpc question tracking, generated cpz/pbz/fbz schemas, gRPC unary adapter; no full wire events/capability lifetimes" },
    .{ .name = "transport", .status = .partial, .notes = "TCP + TLS (test identity + PEM cert/key/CA) + HTTP/2 (h2c) + HTTP/3 over QUIC + WebTransport frame adapters via netz+zio, optional LZ4 frame compression; RDMA/DPDK absent" },
    .{ .name = "device", .status = .partial, .notes = "DMA-BUF + CUDA alloc/copy/IPC/cross-process + synthetic topology + dynamic NCCL/NVSHMEM/GPUDirect adapters + NVML GPU probe; vendor libraries absent on this host" },
    .{ .name = "ros", .status = .partial, .notes = "optional r2z ByteMultiArray bridge, Trigger service bridge, Fibonacci action bridge and QoS mapping (-Dros=true); no custom messages" },
    .{ .name = "zenoh", .status = .partial, .notes = "local key-expression adapter subset over commz IPC; no Zenoh wire protocol" },
    .{ .name = "record", .status = .partial, .notes = "MCAP recording, file persistence, replay and diagnostics (channel/byte/time/sequence summary) via mcap; no live subscription daemon" },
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
}
