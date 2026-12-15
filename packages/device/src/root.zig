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

/// Platform support for importing these handle kinds.
pub fn supported(kind: MemoryKind) bool {
    return switch (kind) {
        .dma_buf_fd, .cuda_ipc_handle => builtin.os.tag == .linux,
        else => false,
    };
}

pub const Probe = enum { unsupported_platform, runtime_missing, unavailable, permission_denied, available };

/// Probe allocation support for this process without selecting a CUDA device.
pub fn probe(kind: MemoryKind) Probe {
    if (!supported(kind)) return .unsupported_platform;
    switch (kind) {
        .dma_buf_fd => return switch (dmabuf.allocationAccess()) {
            .unsupported_platform => .unsupported_platform,
            .unavailable => .unavailable,
            .permission_denied => .permission_denied,
            .available => .available,
        },
        .cuda_ipc_handle => {
            var cuda = cuda_ipc.Cuda.init() catch return .runtime_missing;
            defer cuda.deinit();
            const count = cuda.deviceCount() catch return .unavailable;
            return if (count > 0) .available else .unavailable;
        },
        else => unreachable,
    }
}

pub fn available(kind: MemoryKind) bool {
    return probe(kind) == .available;
}

test "device: platform support and allocation availability are separate" {
    try std.testing.expectEqual(builtin.os.tag == .linux, supported(.dma_buf_fd));
    try std.testing.expectEqual(Probe.unsupported_platform, probe(.nvshmem_ptr));
    try std.testing.expect(!available(.nvshmem_ptr));
}
