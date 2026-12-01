//! Single-host device memory domains. DMA-BUF is implemented via
//! `/dev/udmabuf` and `/dev/dma_heap/system`; CUDA IPC and the local topology
//! model are available; NVML probes the local GPU.
//!
//! NCCL/NVSHMEM/GPUDirect are multi-node/multi-device adapters and are
//! deferred: their source remains in the tree but they are not exported or
//! built by default.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");

pub const MemoryDomain = types.MemoryDomain;
pub const MemoryKind = types.MemoryKind;
pub const MemoryHandle = types.MemoryHandle;
pub const DeviceLinkKind = types.DeviceLinkKind;
pub const validateHandle = types.validateHandle;

pub const dmabuf = @import("dmabuf.zig");
pub const topology = @import("topology.zig");
pub const nvml = @import("nvml.zig");
pub const cuda_ipc = @import("cuda_ipc.zig");
pub const DmaBuf = dmabuf.DmaBuf;

pub const Status = enum {
    scaffolded,
    partial,
    implemented,
};

pub fn status() Status {
    return .partial;
}

pub fn available(kind: MemoryKind) bool {
    return switch (kind) {
        .dma_buf_fd => builtin.os.tag == .linux,
        .cuda_ipc_handle => cuda_ipc.available(),
        else => false,
    };
}

test "device: DMA-BUF availability follows the platform" {
    try std.testing.expectEqual(builtin.os.tag == .linux, available(.dma_buf_fd));
    try std.testing.expect(!available(.nvshmem_ptr));
}
