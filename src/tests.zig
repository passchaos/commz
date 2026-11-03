//! Unit-test root. Importing the source files directly (rather than through the
//! `commz` package module) makes Zig collect every module-level `test` block.

const std = @import("std");

test {
    _ = @import("abi.zig");
    _ = @import("platform.zig");
    _ = @import("status.zig");
    _ = @import("core/qos.zig");
    _ = @import("core/types.zig");
    _ = @import("core/endpoint.zig");
    _ = @import("core/participant.zig");
    _ = @import("core/service.zig");
    _ = @import("shm/segment.zig");
    _ = @import("shm/allocator.zig");
    _ = @import("shm/ring.zig");
    _ = @import("shm/topic.zig");
    _ = @import("ipc/control.zig");
    _ = @import("discovery/registry.zig");
    _ = @import("discovery/broker.zig");
    _ = @import("discovery/mdns.zig");
    _ = @import("discovery/udp.zig");
    _ = @import("discovery/ssdp.zig");
    _ = @import("discovery/gossip.zig");
    _ = @import("discovery/persist.zig");
    _ = @import("rpc/root.zig");
    _ = @import("rpc/wire.zig");
    _ = @import("rpc/codec.zig");
    _ = @import("rpc/service.zig");
    _ = @import("rpc/local.zig");
    _ = @import("transport/root.zig");
    _ = @import("transport/tcp.zig");
    _ = @import("transport/http2.zig");
    _ = @import("transport/http3.zig");
    _ = @import("transport/webtransport.zig");
    _ = @import("transport/compression.zig");
    _ = @import("transport/tls.zig");
    _ = @import("device/root.zig");
    _ = @import("device/types.zig");
    _ = @import("device/dmabuf.zig");
    _ = @import("device/cuda_ipc.zig");
    _ = @import("device/topology.zig");
    _ = @import("device/nccl.zig");
    _ = @import("device/nvshmem.zig");
    _ = @import("device/gpudirect.zig");
    _ = @import("device/nvml.zig");
    _ = @import("ros/root.zig");
    _ = @import("zenoh/root.zig");
    _ = @import("record/root.zig");
}

test "unit root: implementation status is explicit" {
    const status = @import("status.zig");
    try std.testing.expectEqual(status.Status.implemented, status.find("shm/abi").?.status);
    try std.testing.expectEqual(status.Status.partial, status.find("rpc").?.status);
    try std.testing.expectEqual(status.Status.partial, status.find("transport").?.status);
    try std.testing.expectEqual(status.Status.partial, status.find("device").?.status);
}
