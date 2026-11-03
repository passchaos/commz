//! Shared-memory segment lifecycle: memfd creation, `mmap(MAP_SHARED)` attach,
//! explicit header validation, and stale-owner reclamation.
//!
//! Linux is the primary target. `memfd_create` + `SCM_RIGHTS` is used instead of
//! `shm_open` so that a segment can be transferred without a filesystem name.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const abi = @import("../abi.zig");
const platform = @import("../platform.zig");

pub const Config = struct {
    name: []const u8 = "commz",
    segment_id: u32 = 0,
    block_size: u64 = 4096,
    block_count: u64 = 256,
    ring_capacity: u64 = 64,
    owner_pid: u32 = 0,
};

pub const Error = error{
    UnsupportedPlatform,
    InvalidName,
    InvalidConfiguration,
    TruncateFailed,
    InvalidHeader,
    VersionMismatch,
    SegmentTooLarge,
    SegmentNotStale,
    OutOfMemory,
} || posix.MMapError || posix.MemFdCreateError;

pub const Segment = struct {
    fd: posix.fd_t,
    memory: []align(std.heap.page_size_min) u8,
    header: *abi.SegmentHeader,
    owns_fd: bool,
    owns_mapping: bool,

    const page_size = std.heap.page_size_min;

    pub fn create(config: Config) Error!Segment {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
        if (config.name.len == 0 or config.name.len > abi.max_name_len) return error.InvalidName;

        const layout = abi.Layout.compute(
            config.block_size,
            config.block_count,
            config.ring_capacity,
            page_size,
        ) catch |err| switch (err) {
            error.LayoutOverflow => return error.SegmentTooLarge,
            else => return error.InvalidConfiguration,
        };

        const fd = try posix.memfd_create(config.name, posix.MFD.CLOEXEC | posix.MFD.ALLOW_SEALING);
        errdefer _ = std.c.close(fd);

        if (std.c.ftruncate(fd, @intCast(layout.total_size)) != 0) return error.TruncateFailed;

        const memory = try posix.mmap(
            null,
            @intCast(layout.total_size),
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        errdefer posix.munmap(memory);

        var segment = Segment{
            .fd = fd,
            .memory = memory,
            .header = @ptrCast(@alignCast(memory.ptr)),
            .owns_fd = true,
            .owns_mapping = true,
        };
        try segment.initialize(config, layout);
        return segment;
    }

    /// Attach to a segment received over a control plane. The caller owns `fd`
    /// after this call on success; on failure the fd is left untouched.
    pub fn attach(fd: posix.fd_t) Error!Segment {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;

        const header_memory = try posix.mmap(
            null,
            abi.segment_header_bytes,
            .{ .READ = true, .WRITE = false },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        defer posix.munmap(header_memory);

        const probe: *const abi.SegmentHeader = @ptrCast(@alignCast(header_memory.ptr));
        if (probe.magic != abi.magic) return error.InvalidHeader;
        if (probe.abi_version != abi.abi_version) return error.VersionMismatch;
        if (!probe.isValid()) return error.InvalidHeader;

        const total_size = probe.total_size;
        const memory = try posix.mmap(
            null,
            @intCast(total_size),
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        );
        errdefer posix.munmap(memory);

        const header: *abi.SegmentHeader = @ptrCast(@alignCast(memory.ptr));
        if (!header.isValid()) return error.InvalidHeader;

        return .{
            .fd = fd,
            .memory = memory,
            .header = header,
            .owns_fd = true,
            .owns_mapping = true,
        };
    }

    /// Attach without taking ownership of the descriptor.
    pub fn attachBorrowed(fd: posix.fd_t) Error!Segment {
        var segment = try attach(fd);
        segment.owns_fd = false;
        return segment;
    }

    pub fn deinit(self: *Segment) void {
        if (self.owns_mapping) {
            posix.munmap(self.memory);
            self.owns_mapping = false;
        }
        if (self.owns_fd) {
            _ = std.c.close(self.fd);
            self.owns_fd = false;
        }
    }

    pub fn markStale(self: *Segment) void {
        const old = @atomicLoad(u32, &self.header.flags, .acquire);
        @atomicStore(u32, &self.header.flags, old | abi.Flags.stale, .release);
    }

    pub fn isStale(self: *const Segment) bool {
        const flags = @atomicLoad(u32, &self.header.flags, .acquire);
        if (flags & abi.Flags.stale != 0) return true;
        return !self.ownerAlive();
    }

    pub fn ownerAlive(self: *const Segment) bool {
        return platform.processAlive(self.header.owner_pid);
    }

    /// Reset the allocator and ring after the owner has died. The segment
    /// generation is bumped so every handle issued before the crash is stale.
    /// Returns `error.SegmentNotStale` when the owner is still alive unless
    /// `force` is set.
    pub fn reclaim(self: *Segment, force: bool) Error!void {
        if (!force and !self.isStale()) return error.SegmentNotStale;

        const header = self.header;
        header.generation +%= 1;
        if (header.generation == 0) header.generation = 1;
        header.owner_pid = platform.pid();
        header.flags = abi.Flags.owner_alive;

        header.ring_head.store(0, .release);
        header.ring_tail.store(0, .release);
        header.loan_count.store(0, .release);
        header.published_count.store(0, .release);
        header.dropped_count.store(0, .release);
        header.free_count.store(header.block_count, .release);
        header.latched_offset.store(0, .release);
        header.latched_generation.store(0, .release);
        header.latched_length.store(0, .release);
        header.last_publish_ns.store(0, .release);
        header.liveliness_ns.store(platform.epochNanos(), .release);

        // Rebuild the free list and invalidate every outstanding handle.
        var index: u64 = 0;
        var first_offset: u64 = 0;
        while (index < header.block_count) : (index += 1) {
            const offset = header.data_offset + index * header.block_size;
            const block = self.blockAt(offset);
            block.* = abi.BlockHeader.init();
            block.generation.store(header.generation +% 1, .release);
            block.state.store(@intFromEnum(abi.BlockState.free), .release);
            block.refcount.store(0, .release);
            block.payload_len.store(0, .release);
            if (index + 1 < header.block_count) {
                block.next_free.store(offset + header.block_size, .monotonic);
            } else {
                block.next_free.store(0, .monotonic);
            }
            if (index == 0) first_offset = offset;
        }
        header.free_head.store(first_offset, .release);

        const slots = self.ringSlots();
        var i: u64 = 0;
        while (i < header.ring_capacity) : (i += 1) {
            slots[i] = abi.RingSlot.initEmpty();
            slots[i].seq.store(i, .release);
        }
    }

    pub fn blockAt(self: *const Segment, offset: u64) *abi.BlockHeader {
        return @ptrCast(@alignCast(self.memory.ptr + offset));
    }

    pub fn ringSlots(self: *const Segment) [*]abi.RingSlot {
        return @ptrCast(@alignCast(self.memory.ptr + self.header.ring_offset));
    }

    pub fn name(self: *const Segment) []const u8 {
        const raw = &self.header.name;
        const len = std.mem.indexOfScalar(u8, raw, 0) orelse raw.len;
        return raw[0..len];
    }

    pub fn totalSize(self: *const Segment) u64 {
        return self.header.total_size;
    }

    pub fn segmentId(self: *const Segment) u32 {
        return self.header.segment_id;
    }

    fn initialize(self: *Segment, config: Config, layout: abi.Layout) Error!void {
        const header = self.header;
        header.* = abi.SegmentHeader.initEmpty();
        header.magic = abi.magic;
        header.abi_version = abi.abi_version;
        header.abi_version_minor = abi.abi_version_minor;
        header.header_size = abi.segment_header_bytes;
        header.segment_id = if (config.segment_id != 0) config.segment_id else randomId();
        header.flags = abi.Flags.owner_alive;
        header.owner_pid = if (config.owner_pid != 0) config.owner_pid else platform.pid();
        header.generation = randomId64();
        header.total_size = layout.total_size;
        header.block_size = config.block_size;
        header.block_count = config.block_count;
        header.data_offset = layout.data_offset;
        header.ring_offset = layout.ring_offset;
        header.ring_capacity = config.ring_capacity;

        @memset(&header.name, 0);
        @memcpy(header.name[0..config.name.len], config.name);

        header.free_head.store(0, .release);
        header.free_count.store(config.block_count, .release);
        header.liveliness_ns.store(platform.epochNanos(), .release);

        var index: u64 = 0;
        var first_offset: u64 = 0;
        while (index < config.block_count) : (index += 1) {
            const offset = layout.data_offset + index * layout.block_stride;
            const block = self.blockAt(offset);
            block.* = abi.BlockHeader.init();
            if (index + 1 < config.block_count) {
                block.next_free.store(offset + layout.block_stride, .monotonic);
            } else {
                block.next_free.store(0, .monotonic);
            }
            if (index == 0) first_offset = offset;
        }
        header.free_head.store(first_offset, .release);

        const slots = self.ringSlots();
        var i: u64 = 0;
        while (i < config.ring_capacity) : (i += 1) {
            slots[i] = abi.RingSlot.initEmpty();
            slots[i].seq.store(i, .monotonic);
        }

        if (!header.isValid()) return error.InvalidHeader;
    }

    fn randomId() u32 {
        const value = platform.randomU32();
        return if (value == 0) 1 else value;
    }

    fn randomId64() u64 {
        const value = platform.randomU64();
        return if (value == 0) 1 else value;
    }
};

test "segment: create/attach round trip preserves layout" {
    var created = try Segment.create(.{ .name = "commz-test", .block_size = 1024, .block_count = 32, .ring_capacity = 8 });
    defer created.deinit();

    var attached = try Segment.attachBorrowed(created.fd);
    defer attached.deinit();

    try std.testing.expectEqual(created.header.segment_id, attached.header.segment_id);
    try std.testing.expectEqual(created.header.total_size, attached.header.total_size);
    try std.testing.expectEqualStrings("commz-test", attached.name());
    try std.testing.expect(attached.header.isValid());
}

test "segment: hostile header is rejected" {
    var created = try Segment.create(.{ .name = "commz-hostile", .block_size = 1024, .block_count = 16, .ring_capacity = 8 });
    defer created.deinit();

    const saved = created.header.magic;
    created.header.magic = 0;
    defer created.header.magic = saved;

    try std.testing.expectError(error.InvalidHeader, Segment.attachBorrowed(created.fd));
}

test "segment: reclaim invalidates stale handles and resets queue" {
    var created = try Segment.create(.{ .name = "commz-reclaim", .block_size = 1024, .block_count = 16, .ring_capacity = 8 });
    defer created.deinit();

    const stale_generation = created.header.generation;
    created.header.owner_pid = 999_999_999; // no such process
    try created.reclaim(false);
    try std.testing.expect(created.header.generation != stale_generation);
    try std.testing.expectEqual(@as(u64, 0), created.header.ring_head.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), created.header.ring_tail.load(.acquire));
    try std.testing.expectEqual(created.header.block_count, created.header.free_count.load(.acquire));
}
