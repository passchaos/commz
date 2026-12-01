//! GPUDirect RDMA model. This module does not implement an RDMA stack; it
//! checks whether CUDA IPC and an RDMA verbs library are present and whether a
//! topology path includes a network link.

const std = @import("std");
const types = @import("types.zig");
const topology = @import("topology.zig");
const cuda_ipc = @import("cuda_ipc.zig");

pub fn rdmaRuntimeAvailable() bool {
    var lib = std.DynLib.open("libibverbs.so.1") catch return false;
    lib.close();
    return true;
}

pub fn available() bool {
    return cuda_ipc.available() and rdmaRuntimeAvailable();
}

/// A path is GPUDirect-capable when it reaches the target and includes a
/// network/remote link rather than only PCIe/NVLink local links.
pub fn canTransfer(topo: *const topology.Topology, from: topology.DeviceId, to: topology.DeviceId) bool {
    if (!topo.hasPath(from, to)) return false;
    for (topo.links.items) |link| {
        if (link.kind == .network) return true;
    }
    return false;
}

pub fn memoryHandle(length: u64, device_id: u32) types.MemoryHandle {
    return .{
        .domain = .remote,
        .kind = .rdma_mr,
        .offset = 0,
        .length = length,
        .device_id = device_id,
    };
}

test "gpudirect: network links enable the model" {
    var topo = topology.Topology.init(std.testing.allocator);
    defer topo.deinit();
    try topo.addDevice(0, "host", &.{ .host, .shm });
    try topo.addDevice(1, "remote", &.{.remote});
    try topo.addLink(.{ .from = 0, .to = 1, .kind = .network });
    try std.testing.expect(canTransfer(&topo, 0, 1));
    try std.testing.expect(!canTransfer(&topo, 1, 0));
    try std.testing.expectEqual(@as(u64, 4096), memoryHandle(4096, 1).length);
}
