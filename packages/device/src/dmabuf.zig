//! DMA-BUF adapter (Linux). Two allocation paths are supported:
//!
//! - `createFromMemfd` wraps a sealed memfd with `/dev/udmabuf`
//! - `createFromHeap` allocates from `/dev/dma_heap/system` (usually root-only)
//!
//! DMA-BUF descriptors are ordinary file descriptors, so they can be shared
//! with the existing `SCM_RIGHTS` control plane. CUDA IPC/NVSHMEM/NCCL
//! adapters are not implemented.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;
const types = @import("types.zig");

pub const Error = error{
    UnsupportedPlatform,
    OpenFailed,
    PermissionDenied,
    InvalidArgument,
    IoctlFailed,
    OutOfMemory,
    NotPageAligned,
    SealFailed,
    MapFailed,
};

const UdmaBufCreate = extern struct {
    memfd: u32,
    flags: u32,
    offset: u64,
    size: u64,
};

const DmaHeapAllocation = extern struct {
    len: u64,
    fd: u32,
    fd_flags: u32,
    heap_flags: u64,
};

const DmaBufSync = extern struct {
    flags: u64,
};

const UDMABUF_CREATE: u32 = 0x40187542; // _IOW('u', 0x42, struct udmabuf_create)
const DMA_HEAP_IOCTL_ALLOC: u32 = 0xC0184800; // _IOWR('H', 0x00, struct dma_heap_allocation_data)
const DMA_BUF_IOCTL_SYNC: u32 = 0x40086200; // _IOW('b', 0x00, struct dma_buf_sync)

const F_ADD_SEALS: c_int = 1033;
const F_SEAL_SHRINK: c_int = 2;

pub const SyncFlags = struct {
    pub const read: u64 = 1 << 0;
    pub const write: u64 = 2 << 0;
    pub const read_write: u64 = read | write;
    pub const start: u64 = 0 << 2;
    pub const end: u64 = 1 << 2;
};

/// Add `F_SEAL_SHRINK`, which `/dev/udmabuf` requires before wrapping a memfd.
pub fn sealForUdmaBuf(fd: posix.fd_t) Error!void {
    if (std.c.fcntl(fd, F_ADD_SEALS, F_SEAL_SHRINK) != 0) return error.SealFailed;
}

pub const AllocationAccess = enum { unsupported_platform, unavailable, permission_denied, available };

/// Check whether the current process can open a Linux allocation endpoint.
/// Descriptor import works independently of these allocation endpoints.
pub fn allocationAccess() AllocationAccess {
    if (builtin.os.tag != .linux) return .unsupported_platform;
    var denied = false;
    for ([_][:0]const u8{ "/dev/udmabuf", "/dev/dma_heap/system" }) |path| {
        const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true });
        switch (posix.errno(fd)) {
            .SUCCESS => {
                _ = std.c.close(fd);
                return .available;
            },
            .ACCES, .PERM => denied = true,
            else => {},
        }
    }
    return if (denied) .permission_denied else .unavailable;
}

pub const DmaBuf = struct {
    fd: posix.fd_t,
    len: u64,
    memory: ?[]align(std.heap.page_size_min) u8 = null,
    owns_fd: bool = true,

    pub fn createFromMemfd(memfd: posix.fd_t, offset: u64, size: u64) Error!DmaBuf {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
        if (size == 0 or offset % std.heap.page_size_min != 0 or size % std.heap.page_size_min != 0) {
            return error.NotPageAligned;
        }
        const device_fd = openDevice("/dev/udmabuf") orelse return error.PermissionDenied;
        defer _ = std.c.close(device_fd);

        var request = UdmaBufCreate{
            .memfd = @intCast(memfd),
            .flags = 0,
            .offset = offset,
            .size = size,
        };
        const rc = linux.ioctl(device_fd, UDMABUF_CREATE, @intFromPtr(&request));
        try checkIoctl(rc);
        const dma_fd: posix.fd_t = @intCast(rc);
        return adopt(dma_fd, size);
    }

    /// Allocate from `/dev/dma_heap/system`. This path is commonly root-only.
    pub fn createFromHeap(size: u64) Error!DmaBuf {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
        if (size == 0 or size % std.heap.page_size_min != 0) return error.NotPageAligned;

        const heap_fd = openDevice("/dev/dma_heap/system") orelse return error.PermissionDenied;
        defer _ = std.c.close(heap_fd);

        const fd_flags: u32 = @bitCast(posix.O{ .ACCMODE = .RDWR, .CLOEXEC = true });
        var request = DmaHeapAllocation{
            .len = size,
            .fd = 0,
            .fd_flags = fd_flags,
            .heap_flags = 0,
        };
        const rc = linux.ioctl(heap_fd, DMA_HEAP_IOCTL_ALLOC, @intFromPtr(&request));
        try checkIoctl(rc);
        return adopt(@intCast(request.fd), size);
    }

    /// Adopt a DMA-BUF descriptor received over `SCM_RIGHTS`.
    pub fn fromFd(fd: posix.fd_t, size: u64) Error!DmaBuf {
        return adopt(fd, size);
    }

    fn adopt(fd: posix.fd_t, size: u64) Error!DmaBuf {
        var buffer = DmaBuf{ .fd = fd, .len = size };
        errdefer _ = std.c.close(fd);
        buffer.memory = posix.mmap(
            null,
            @intCast(size),
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        ) catch return error.MapFailed;
        return buffer;
    }

    pub fn deinit(self: *DmaBuf) void {
        if (self.memory) |memory| {
            posix.munmap(memory);
            self.memory = null;
        }
        if (self.owns_fd) {
            _ = std.c.close(self.fd);
            self.owns_fd = false;
        }
    }

    pub fn slice(self: *DmaBuf) []u8 {
        return self.memory orelse &.{};
    }

    pub fn sync(self: *DmaBuf, flags: u64) Error!void {
        var request = DmaBufSync{ .flags = flags };
        const rc = linux.ioctl(self.fd, DMA_BUF_IOCTL_SYNC, @intFromPtr(&request));
        try checkIoctl(rc);
    }

    pub fn handle(self: *const DmaBuf) types.MemoryHandle {
        return .{
            .domain = .device,
            .kind = .dma_buf_fd,
            .offset = 0,
            .length = self.len,
        };
    }
};

fn openDevice(path: [:0]const u8) ?posix.fd_t {
    const fd = std.c.open(
        path.ptr,
        posix.O{ .ACCMODE = .RDWR, .CLOEXEC = true },
    );
    return if (fd >= 0) @intCast(fd) else null;
}

fn checkIoctl(rc: usize) Error!void {
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .ACCES, .PERM => return error.PermissionDenied,
        .INVAL => return error.InvalidArgument,
        .NOMEM => return error.OutOfMemory,
        else => return error.IoctlFailed,
    }
}

test "dmabuf: udmabuf wraps a sealed memfd and maps it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;

    const mfd_flags: u32 = if (builtin.os.tag == .linux)
        posix.MFD.CLOEXEC | posix.MFD.ALLOW_SEALING
    else
        0;
    const memfd = try posix.memfd_create("commz-dmabuf-test", mfd_flags);
    defer _ = std.c.close(memfd);
    if (std.c.ftruncate(memfd, std.heap.page_size_min) != 0) return error.TruncateFailed;
    sealForUdmaBuf(memfd) catch return error.SkipZigTest;

    const mem = try posix.mmap(
        null,
        std.heap.page_size_min,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .SHARED },
        memfd,
        0,
    );
    defer posix.munmap(mem);
    mem[0] = 0x5A;

    var dma = DmaBuf.createFromMemfd(memfd, 0, std.heap.page_size_min) catch |err| switch (err) {
        error.PermissionDenied, error.OpenFailed, error.IoctlFailed => return error.SkipZigTest,
        else => return err,
    };
    defer dma.deinit();

    try dma.sync(SyncFlags.start | SyncFlags.read_write);
    try std.testing.expectEqual(@as(u8, 0x5A), dma.slice()[0]);
    try dma.sync(SyncFlags.end | SyncFlags.read_write);
    try std.testing.expectEqual(@as(u64, std.heap.page_size_min), dma.handle().length);
}

test "dmabuf: non-page-aligned requests are rejected" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    try std.testing.expectError(error.NotPageAligned, DmaBuf.createFromMemfd(0, 1, 4096));
    try std.testing.expectError(error.NotPageAligned, DmaBuf.createFromMemfd(0, 0, 1));
}

test "dmabuf: descriptor received over SCM_RIGHTS is adopted" {
    const ipc = @import("ipc");
    const control = ipc.ipc.control;
    var pair = try control.socketPair();
    defer {
        pair[0].close();
        pair[1].close();
    }

    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "/tmp/commz-dmabuf-offer-{d}", .{std.c.getpid()});
    const flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd = std.c.open(path.ptr, flags, @as(c_uint, 0o600));
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    defer _ = std.c.unlink(path.ptr);
    if (std.c.ftruncate(fd, 4096) != 0) return error.InvalidArgument;

    try pair[0].sendFdOffer("dmabuf/test", control.FdKind.dma_buf, fd);
    var offer = try pair[1].receiveFdOffer();
    var buffer = try DmaBuf.fromFd(offer.fd, 4096);
    offer.fd = -1;
    defer buffer.deinit();

    @memcpy(buffer.slice()[0..4], "data");
    try std.testing.expectEqualStrings("data", buffer.slice()[0..4]);
}
