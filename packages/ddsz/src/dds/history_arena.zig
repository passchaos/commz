//! Bump-allocation arena for writer history payloads.
//!
//! Reliable and durable writers copy every sample into history. Allocating
//! each copy on its own makes a large sample pay an mmap/munmap pair per
//! write (about 24 us for 64 KiB on the reference host). Payloads are packed
//! into chunks instead, so an allocation is usually an offset bump, and a
//! chunk returns to a free list once every sample it holds has left history.
//!
//! KEEP_LAST writers therefore recycle a single chunk forever, while KEEP_ALL
//! writers amortize the mapping cost over several samples per chunk.

const std = @import("std");

/// Sentinel for `Allocation.chunk`: the allocation does not belong to a
/// chunk (zero-length payloads) and must not be released through the arena.
pub const no_chunk: u32 = std.math.maxInt(u32);

/// Smallest chunk, so short samples still amortize the mapping cost.
const chunk_min_bytes: usize = 64 * 1024;
/// Largest chunk; a payload above this still gets a dedicated chunk.
const chunk_max_bytes: usize = 4 * 1024 * 1024;
/// Target samples per chunk, used to size chunks for large payloads.
const chunk_samples: usize = 16;
/// Keeps sample slices naturally aligned for the CDR readers downstream.
const chunk_align: usize = 8;

/// Bytes to map for a chunk that must hold at least `len` bytes.
fn chunkBytes(len: usize) usize {
    const aligned = std.mem.alignForward(usize, len, chunk_align);
    const target = aligned *| chunk_samples;
    const bounded = @min(@max(target, chunk_min_bytes), chunk_max_bytes);
    return @max(bounded, aligned);
}

pub const Chunk = struct {
    data: []u8,
    /// Next free offset in `data`.
    used: usize = 0,
    /// Samples still referencing this chunk.
    live: u32 = 0,
};

pub const Allocation = struct {
    bytes: []u8,
    chunk: u32,
};

pub const Arena = struct {
    chunks: std.ArrayListUnmanaged(Chunk) = .empty,
    /// Indices of chunks with no live samples, available for reuse.
    free_chunks: std.ArrayListUnmanaged(u32) = .empty,
    /// Chunk currently receiving bump allocations, `no_chunk` when none has
    /// room left.
    active: u32 = no_chunk,
    /// Idle backing memory is bounded independently of the live DDS history.
    max_cached_bytes: usize = 64 * 1024 * 1024,
    cached_bytes: usize = 0,

    pub const Error = error{OutOfMemory};

    /// Reserve `len` bytes. The returned bytes are uninitialized; the caller
    /// copies the payload in.
    pub fn alloc(self: *Arena, gpa: std.mem.Allocator, len: usize) Error!Allocation {
        if (len == 0) return .{ .bytes = &.{}, .chunk = no_chunk };
        const aligned = std.mem.alignForward(usize, len, chunk_align);
        if (self.active != no_chunk) {
            const chunk = &self.chunks.items[self.active];
            if (chunk.used + aligned <= chunk.data.len) {
                const offset = chunk.used;
                chunk.used += aligned;
                chunk.live += 1;
                return .{ .bytes = chunk.data[offset .. offset + len], .chunk = self.active };
            }
            self.active = no_chunk;
        }
        if (self.takeFreeChunk(aligned)) |index| {
            const chunk = &self.chunks.items[index];
            self.cached_bytes -= chunk.data.len;
            chunk.used = aligned;
            chunk.live = 1;
            self.active = index;
            return .{ .bytes = chunk.data[0..len], .chunk = index };
        }
        const data = gpa.alloc(u8, chunkBytes(len)) catch return error.OutOfMemory;
        // A trimmed chunk keeps its descriptor so mixed-size workloads do
        // not accumulate empty entries either.
        for (self.chunks.items, 0..) |*chunk, i| {
            if (chunk.data.len != 0) continue;
            chunk.* = .{ .data = data, .used = aligned, .live = 1 };
            const index: u32 = @intCast(i);
            self.active = index;
            return .{ .bytes = data[0..len], .chunk = index };
        }
        if (self.chunks.items.len >= std.math.maxInt(u32)) {
            gpa.free(data);
            return error.OutOfMemory;
        }
        // Release is allocation-free: every descriptor has a reserved
        // free-list slot before the allocation becomes visible.
        self.free_chunks.ensureTotalCapacity(gpa, self.chunks.items.len + 1) catch {
            gpa.free(data);
            return error.OutOfMemory;
        };
        const index: u32 = @intCast(self.chunks.items.len);
        self.chunks.append(gpa, .{ .data = data, .used = aligned, .live = 1 }) catch {
            gpa.free(data);
            return error.OutOfMemory;
        };
        self.active = index;
        return .{ .bytes = data[0..len], .chunk = index };
    }

    fn takeFreeChunk(self: *Arena, needed: usize) ?u32 {
        // The usual fixed-size stream reuses the last chunk in O(1).
        // Search older chunks only when a smaller one hides a usable block.
        var i = self.free_chunks.items.len;
        while (i != 0) {
            i -= 1;
            const index = self.free_chunks.items[i];
            if (self.chunks.items[index].data.len < needed) continue;
            _ = self.free_chunks.swapRemove(i);
            return index;
        }
        return null;
    }

    /// Release one allocation obtained from `alloc`. A chunk whose last live
    /// sample leaves history becomes reusable.
    pub fn free(self: *Arena, gpa: std.mem.Allocator, chunk_index: u32) void {
        if (chunk_index == no_chunk) return;
        const chunk = &self.chunks.items[chunk_index];
        std.debug.assert(chunk.live > 0);
        chunk.live -= 1;
        if (chunk.live != 0) return;
        chunk.used = 0;
        if (self.active == chunk_index) self.active = no_chunk;
        if (chunk.data.len > self.max_cached_bytes -| self.cached_bytes) {
            gpa.free(chunk.data);
            chunk.data = &.{};
            return;
        }
        self.cached_bytes += chunk.data.len;
        self.free_chunks.appendAssumeCapacity(chunk_index);
    }

    pub fn deinit(self: *Arena, gpa: std.mem.Allocator) void {
        for (self.chunks.items) |chunk| gpa.free(chunk.data);
        self.chunks.deinit(gpa);
        self.free_chunks.deinit(gpa);
    }
};

test "history arena packs small payloads into one chunk" {
    var arena: Arena = .{};
    defer arena.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;

    const first = try arena.alloc(gpa, 100);
    const second = try arena.alloc(gpa, 200);
    try std.testing.expectEqual(first.chunk, second.chunk);
    try std.testing.expectEqual(@as(usize, 1), arena.chunks.items.len);
    try std.testing.expectEqual(@as(usize, 2), arena.chunks.items[0].live);
    try std.testing.expectEqual(@as(usize, 304), arena.chunks.items[0].used);

    @memcpy(first.bytes, &([_]u8{7} ** 100));
    @memcpy(second.bytes, &([_]u8{9} ** 200));
    try std.testing.expectEqual(@as(u8, 7), first.bytes[99]);
    try std.testing.expectEqual(@as(u8, 9), second.bytes[199]);

    arena.free(gpa, first.chunk);
    arena.free(gpa, second.chunk);
    try std.testing.expectEqual(@as(usize, 1), arena.free_chunks.items.len);
    try std.testing.expectEqual(no_chunk, arena.active);
}

test "history arena recycles a chunk after its last sample is freed" {
    var arena: Arena = .{};
    defer arena.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;

    const first = try arena.alloc(gpa, 4096);
    const chunk_index = first.chunk;
    arena.free(gpa, chunk_index);

    const second = try arena.alloc(gpa, 4096);
    try std.testing.expectEqual(chunk_index, second.chunk);
    try std.testing.expectEqual(@as(usize, 0), arena.free_chunks.items.len);
    try std.testing.expectEqual(chunk_index, arena.active);
    try std.testing.expectEqual(@as(usize, 1), arena.chunks.items[chunk_index].live);
}

test "history arena keeps a chunk while any sample is live" {
    var arena: Arena = .{};
    defer arena.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;

    const first = try arena.alloc(gpa, 1024);
    const second = try arena.alloc(gpa, 1024);
    arena.free(gpa, first.chunk);
    try std.testing.expectEqual(@as(usize, 0), arena.free_chunks.items.len);
    try std.testing.expectEqual(@as(u32, 1), arena.chunks.items[first.chunk].live);
    arena.free(gpa, second.chunk);
    try std.testing.expectEqual(@as(usize, 1), arena.free_chunks.items.len);
}

test "history arena gives large payloads a dedicated chunk and reuses it" {
    var arena: Arena = .{};
    defer arena.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;

    const big_len = 1024 * 1024;
    const big = try arena.alloc(gpa, big_len);
    try std.testing.expectEqual(@as(usize, 4 * 1024 * 1024), arena.chunks.items[big.chunk].data.len);
    arena.free(gpa, big.chunk);

    const again = try arena.alloc(gpa, big_len);
    try std.testing.expectEqual(big.chunk, again.chunk);
}

test "history arena skips a free chunk that is too small" {
    var arena: Arena = .{};
    defer arena.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;

    const small = try arena.alloc(gpa, 64);
    try std.testing.expectEqual(@as(usize, chunk_min_bytes), arena.chunks.items[small.chunk].data.len);
    arena.free(gpa, small.chunk);

    // The 64 KiB chunk cannot hold 4 MiB, so a new chunk is allocated and the
    // small one stays available for later small payloads.
    const large = try arena.alloc(gpa, 4 * 1024 * 1024);
    try std.testing.expect(large.chunk != small.chunk);
    try std.testing.expectEqual(@as(usize, 1), arena.free_chunks.items.len);

    const small_again = try arena.alloc(gpa, 64);
    try std.testing.expectEqual(small.chunk, small_again.chunk);
    try std.testing.expectEqual(@as(usize, 0), arena.free_chunks.items.len);
}

test "history arena mixed payload sizes reuse older large chunks" {
    var arena: Arena = .{};
    defer arena.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;
    for (0..32) |_| {
        const large = try arena.alloc(gpa, 5 * 1024 * 1024);
        const small = try arena.alloc(gpa, 16);
        arena.free(gpa, large.chunk);
        arena.free(gpa, small.chunk);
        try std.testing.expectEqual(@as(usize, 2), arena.chunks.items.len);
        try std.testing.expectEqual(@as(usize, 5 * 1024 * 1024 + chunk_min_bytes), arena.cached_bytes);
    }
}

test "history arena trims idle capacity and reuses trimmed descriptors" {
    var arena: Arena = .{ .max_cached_bytes = chunk_min_bytes };
    defer arena.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;
    for (0..32) |_| {
        const large = try arena.alloc(gpa, 5 * 1024 * 1024);
        const small = try arena.alloc(gpa, 16);
        arena.free(gpa, large.chunk);
        // A live allocation must survive trimming another chunk.
        @memset(small.bytes, 0x5a);
        try std.testing.expectEqual(@as(u8, 0x5a), small.bytes[15]);
        arena.free(gpa, small.chunk);
        try std.testing.expectEqual(@as(usize, 2), arena.chunks.items.len);
        try std.testing.expectEqual(chunk_min_bytes, arena.cached_bytes);
    }
}

test "history arena returns the sentinel for zero-length payloads" {
    var arena: Arena = .{};
    defer arena.deinit(std.testing.allocator);
    const gpa = std.testing.allocator;

    const empty = try arena.alloc(gpa, 0);
    try std.testing.expectEqual(no_chunk, empty.chunk);
    try std.testing.expectEqual(@as(usize, 0), empty.bytes.len);
    try std.testing.expectEqual(@as(usize, 0), arena.chunks.items.len);
    arena.free(gpa, empty.chunk);
}
