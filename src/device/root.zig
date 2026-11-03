//! Device memory domains. DMA-BUF is implemented via `/dev/udmabuf` and
//! `/dev/dma_heap/system`; CUDA IPC, NVSHMEM/NCCL/GPUDirect and topology
//! discovery remain scaffolding.

const std = @import("std");
const types = @import("types.zig");

pub const MemoryDomain = types.MemoryDomain;
pub const MemoryKind = types.MemoryKind;
pub const MemoryHandle = types.MemoryHandle;
pub const DeviceLinkKind = types.DeviceLinkKind;
pub const validateHandle = types.validateHandle;

pub const dmabuf = @import("dmabuf.zig");
pub const topology = @import("topology.zig");
pub const nccl = @import("nccl.zig");
pub const nvshmem = @import("nvshmem.zig");
pub const gpudirect = @import("gpudirect.zig");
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
        .dma_buf_fd => true,
        .cuda_ipc_handle => cuda_ipc.available(),
        else => false,
    };
}

test "device: DMA-BUF is available and CUDA depends on the host runtime" {
    try std.testing.expect(available(.dma_buf_fd));
    try std.testing.expect(!available(.nvshmem_ptr));
}
