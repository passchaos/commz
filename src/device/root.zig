//! Heterogeneous memory-domain scaffolding. Types are explicit and bounded;
//! DMA-BUF, CUDA IPC, NVSHMEM/NCCL/GPUDirect adapters are not implemented.

const std = @import("std");

pub const MemoryDomain = enum(u8) {
    host,
    shm,
    device,
    remote,
};

pub const MemoryKind = enum(u8) {
    host_ptr,
    shm_offset,
    dma_buf_fd,
    cuda_ipc_handle,
    nvshmem_ptr,
    rdma_mr,
};

pub const MemoryHandle = struct {
    domain: MemoryDomain,
    kind: MemoryKind,
    /// Offset into a shared segment or a numeric device id. Never a raw pointer
    /// when the handle crosses a process boundary.
    offset: u64 = 0,
    length: u64 = 0,
    device_id: u32 = 0,
    generation: u32 = 0,
};

pub const DeviceLinkKind = enum(u8) {
    pcie,
    nvlink,
    xgmi,
    cxl,
    network,
};

pub const Status = enum {
    scaffolded,
    implemented,
};

pub fn status() Status {
    return .scaffolded;
}

pub fn validateHandle(handle: MemoryHandle) !void {
    if (handle.length == 0) return error.InvalidLength;
    if (handle.domain == .remote and handle.kind == .host_ptr) return error.InvalidHandle;
    if (handle.kind == .shm_offset and handle.offset == 0) return error.InvalidOffset;
}

test "device: handles validate domain/kind combinations" {
    try validateHandle(.{ .domain = .shm, .kind = .shm_offset, .offset = 64, .length = 32 });
    try std.testing.expectError(error.InvalidLength, validateHandle(.{ .domain = .host, .kind = .host_ptr, .length = 0 }));
    try std.testing.expectError(error.InvalidHandle, validateHandle(.{ .domain = .remote, .kind = .host_ptr, .length = 8 }));
    try std.testing.expectError(error.InvalidOffset, validateHandle(.{ .domain = .shm, .kind = .shm_offset, .length = 8 }));
}
