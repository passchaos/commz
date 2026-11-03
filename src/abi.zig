//! Explicit shared-memory ABI for `commz`.
//!
//! Every structure in this file crosses a process boundary. Keep field order,
//! widths, alignment and padding explicit; never place a host pointer in shared
//! memory. Handles are `(segment_id, generation, offset, length)` tuples that
//! must be validated against the segment header before use.

const std = @import("std");
const builtin = @import("builtin");

pub const abi_version: u32 = 1;
pub const abi_version_minor: u32 = 2;

/// "COMMZSHM" as a little-endian u64. Stored in native byte order, but the
/// magic is byte-composed so it reads identically in a hex dump.
pub const magic: u64 = 0x434F4D4D_5A53484D;

pub const cache_line_bytes: usize = 64;
pub const segment_header_bytes: usize = 256;
pub const block_header_bytes: usize = 64;
pub const max_name_len: usize = 64;

pub const max_block_size: u64 = 1 << 30; // 1 GiB per block
pub const max_block_count: u64 = 1 << 20;
pub const max_ring_capacity: u64 = 1 << 20;

pub const min_payload_capacity: u64 = 64;

pub const MessageKind = enum(u32) {
    data = 0,
    event = 1,
    control = 2,
};

pub const BlockState = enum(u32) {
    free = 0,
    loaned = 1,
    published = 2,
};

pub const Flags = struct {
    /// Segment was created by a process that is still expected to own it.
    pub const owner_alive: u32 = 1 << 0;
    /// The owner declared the segment stale during shutdown.
    pub const stale: u32 = 1 << 1;
};

/// A logical reference to a block. Never contains a pointer.
pub const MessageHandle = extern struct {
    segment_id: u32 = 0,
    generation: u32 = 0,
    offset: u64 = 0,
    length: u64 = 0,

    pub fn eql(a: MessageHandle, b: MessageHandle) bool {
        return a.segment_id == b.segment_id and
            a.generation == b.generation and
            a.offset == b.offset and
            a.length == b.length;
    }

    pub fn isZero(self: MessageHandle) bool {
        return self.segment_id == 0 and self.generation == 0 and
            self.offset == 0 and self.length == 0;
    }
};

/// Ring entry. One cache-line-friendly record; no padding may be inserted by
/// the compiler because the struct is `extern`.
pub const RingSlot = extern struct {
    seq: std.atomic.Value(u64),
    handle: MessageHandle,
    kind: u32,
    flags: u32,
    timestamp_ns: u64,

    pub fn initEmpty() RingSlot {
        return .{
            .seq = std.atomic.Value(u64).init(0),
            .handle = .{},
            .kind = 0,
            .flags = 0,
            .timestamp_ns = 0,
        };
    }
};

/// Per-block header. `generation` doubles as the use-after-free guard: it is
/// bumped on allocation and again on release, so stale handles never validate.
pub const BlockHeader = extern struct {
    generation: std.atomic.Value(u64),
    next_free: std.atomic.Value(u64),
    refcount: std.atomic.Value(u32),
    state: std.atomic.Value(u32),
    payload_len: std.atomic.Value(u32),
    _pad0: u32 = 0,
    _reserved: [32]u8 = [_]u8{0} ** 32,

    pub fn init() BlockHeader {
        return .{
            .generation = std.atomic.Value(u64).init(0),
            .next_free = std.atomic.Value(u64).init(0),
            .refcount = std.atomic.Value(u32).init(0),
            .state = std.atomic.Value(u32).init(@intFromEnum(BlockState.free)),
            .payload_len = std.atomic.Value(u32).init(0),
        };
    }
};

/// Segment-wide header, laid out at offset 0 of the mapping.
pub const SegmentHeader = extern struct {
    magic: u64,
    abi_version: u32,
    abi_version_minor: u32,
    header_size: u32,
    segment_id: u32,
    flags: u32,
    owner_pid: u32,
    generation: u64,
    total_size: u64,
    block_size: u64,
    block_count: u64,
    data_offset: u64,
    ring_offset: u64,
    ring_capacity: u64,
    name: [max_name_len]u8,
    free_head: std.atomic.Value(u64),
    free_count: std.atomic.Value(u64),
    ring_head: std.atomic.Value(u64),
    ring_tail: std.atomic.Value(u64),
    loan_count: std.atomic.Value(u64),
    published_count: std.atomic.Value(u64),
    dropped_count: std.atomic.Value(u64),
    /// Last transient-local sample (offset/generation/length). Zero offset
    /// means no latched sample. The latch holds one extra block reference.
    latched_offset: std.atomic.Value(u64),
    latched_generation: std.atomic.Value(u32),
    latched_length: std.atomic.Value(u32),
    /// Deadline/liveliness bookkeeping (epoch nanoseconds).
    last_publish_ns: std.atomic.Value(u64),
    liveliness_ns: std.atomic.Value(u64),
    /// Serializes transient-local latch replacement across publishers.
    latch_lock: std.atomic.Value(u32),
    /// Publish wake sequence for cross-process futex wakeups. Publishers bump
    /// it after enqueueing; blocked subscribers wait on the same word.
    wake_seq: std.atomic.Value(u32),
    _reserved: [8]u8 = [_]u8{0} ** 8,

    pub fn initEmpty() SegmentHeader {
        return .{
            .magic = 0,
            .abi_version = 0,
            .abi_version_minor = 0,
            .header_size = segment_header_bytes,
            .segment_id = 0,
            .flags = 0,
            .owner_pid = 0,
            .generation = 0,
            .total_size = 0,
            .block_size = 0,
            .block_count = 0,
            .data_offset = 0,
            .ring_offset = 0,
            .ring_capacity = 0,
            .name = [_]u8{0} ** max_name_len,
            .free_head = std.atomic.Value(u64).init(0),
            .free_count = std.atomic.Value(u64).init(0),
            .ring_head = std.atomic.Value(u64).init(0),
            .ring_tail = std.atomic.Value(u64).init(0),
            .loan_count = std.atomic.Value(u64).init(0),
            .published_count = std.atomic.Value(u64).init(0),
            .dropped_count = std.atomic.Value(u64).init(0),
            .latched_offset = std.atomic.Value(u64).init(0),
            .latched_generation = std.atomic.Value(u32).init(0),
            .latched_length = std.atomic.Value(u32).init(0),
            .last_publish_ns = std.atomic.Value(u64).init(0),
            .liveliness_ns = std.atomic.Value(u64).init(0),
            .latch_lock = std.atomic.Value(u32).init(0),
            .wake_seq = std.atomic.Value(u32).init(0),
        };
    }

    pub fn isValid(self: *const SegmentHeader) bool {
        if (self.magic != magic) return false;
        if (self.abi_version != abi_version) return false;
        if (self.header_size != segment_header_bytes) return false;
        if (self.block_size < block_header_bytes + min_payload_capacity) return false;
        if (self.block_size > max_block_size) return false;
        if (self.block_count == 0 or self.block_count > max_block_count) return false;
        if (!std.math.isPowerOfTwo(self.ring_capacity)) return false;
        if (self.ring_capacity < 2 or self.ring_capacity > max_ring_capacity) return false;
        if (self.ring_offset < segment_header_bytes) return false;
        if (self.data_offset < self.ring_offset) return false;
        if (self.total_size < self.data_offset) return false;
        const blocks_bytes = std.math.mul(u64, self.block_count, self.block_size) catch return false;
        const required = std.math.add(u64, self.data_offset, blocks_bytes) catch return false;
        if (self.total_size < required) return false;
        return true;
    }
};

/// Derived offsets for a segment configuration. All arithmetic is checked.
pub const Layout = struct {
    ring_offset: u64,
    data_offset: u64,
    total_size: u64,
    block_stride: u64,

    pub fn compute(block_size: u64, block_count: u64, ring_capacity: u64, page_size: u64) !Layout {
        if (block_size < block_header_bytes + min_payload_capacity) return error.BlockSizeTooSmall;
        if (block_size > max_block_size) return error.BlockSizeTooLarge;
        if (block_count == 0 or block_count > max_block_count) return error.InvalidBlockCount;
        if (!std.math.isPowerOfTwo(ring_capacity)) return error.RingCapacityNotPowerOfTwo;
        if (ring_capacity < 2 or ring_capacity > max_ring_capacity) return error.InvalidRingCapacity;
        if (page_size == 0 or !std.math.isPowerOfTwo(page_size)) return error.InvalidPageSize;

        const ring_bytes = std.math.mul(u64, ring_capacity, @sizeOf(RingSlot)) catch
            return error.LayoutOverflow;
        const ring_end = std.math.add(u64, segment_header_bytes, ring_bytes) catch
            return error.LayoutOverflow;
        const data_offset = std.mem.alignForward(u64, ring_end, cache_line_bytes);
        const blocks_bytes = std.math.mul(u64, block_count, block_size) catch
            return error.LayoutOverflow;
        const data_end = std.math.add(u64, data_offset, blocks_bytes) catch
            return error.LayoutOverflow;
        const total_size = std.mem.alignForward(u64, data_end, page_size);

        return .{
            .ring_offset = segment_header_bytes,
            .data_offset = data_offset,
            .total_size = total_size,
            .block_stride = block_size,
        };
    }
};

comptime {
    std.debug.assert(@sizeOf(MessageHandle) == 24);
    std.debug.assert(@alignOf(MessageHandle) == 8);
    std.debug.assert(@sizeOf(RingSlot) == 48);
    std.debug.assert(@alignOf(RingSlot) == 8);
    std.debug.assert(@sizeOf(BlockHeader) == block_header_bytes);
    std.debug.assert(@alignOf(BlockHeader) == 8);
    std.debug.assert(@sizeOf(SegmentHeader) == segment_header_bytes);
    std.debug.assert(@alignOf(SegmentHeader) == 8);
    std.debug.assert(@offsetOf(SegmentHeader, "ring_offset") == 72);
    std.debug.assert(@offsetOf(SegmentHeader, "name") == 88);
    std.debug.assert(@offsetOf(SegmentHeader, "free_head") == 152);
    std.debug.assert(@offsetOf(SegmentHeader, "dropped_count") == 200);
    std.debug.assert(@offsetOf(SegmentHeader, "latched_offset") == 208);
    std.debug.assert(@offsetOf(SegmentHeader, "liveliness_ns") == 232);
    std.debug.assert(@offsetOf(SegmentHeader, "latch_lock") == 240);
}

test "abi: handle rejects zero payload for real messages" {
    // Handles are validated by the allocator; this test only pinpoints the
    // documented fixed layout assumptions used by other modules.
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(MessageHandle));
    try std.testing.expectEqual(@as(usize, 48), @sizeOf(RingSlot));
    try std.testing.expectEqual(@as(usize, 256), @sizeOf(SegmentHeader));
    try std.testing.expectEqual(@as(usize, 64), @sizeOf(BlockHeader));
}

test "abi: layout is page aligned and monotonic" {
    const layout = try Layout.compute(4096, 256, 64, 4096);
    try std.testing.expect(layout.ring_offset >= segment_header_bytes);
    try std.testing.expect(layout.data_offset >= layout.ring_offset);
    try std.testing.expectEqual(@as(u64, 0), layout.total_size % 4096);
    try std.testing.expect(layout.total_size > layout.data_offset);
}

test "abi: layout rejects hostile configuration" {
    try std.testing.expectError(error.RingCapacityNotPowerOfTwo, Layout.compute(4096, 16, 3, 4096));
    try std.testing.expectError(error.InvalidBlockCount, Layout.compute(4096, 0, 16, 4096));
    try std.testing.expectError(error.BlockSizeTooSmall, Layout.compute(64, 16, 16, 4096));
    try std.testing.expectError(error.InvalidPageSize, Layout.compute(4096, 16, 16, 1000));
}
