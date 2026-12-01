//! RTPS fragmented-sample reassembly bookkeeping.

const std = @import("std");
const types = @import("../rtps/types.zig");

pub const FragKey = struct {
    writer: types.Guid,
    sn: i64,
};

pub const FragmentAssembly = struct {
    data: []u8,
    bitmap: []u8,
    sample_size: u32,
    fragment_size: u16,
    total_fragments: u32,
    received_count: u32,
    /// Zero-based end of the contiguous received prefix, maintained by mark.
    first_missing_fragment: u32 = 0,
    last_seen_ns: i64,
    feedback: @import("reader/fragment_feedback_retry.zig").State = .{},
    /// Inline QoS of the sample (from any fragment that carried it), copied so
    /// it survives past the receive buffer. Carries PID_COHERENT_SET and the
    /// status/key-hash parameters for fragmented samples.
    inline_qos: ?[]u8 = null,
    inline_endian: types.Endian = .little,

    pub fn isReceived(self: *const FragmentAssembly, index: u32) bool {
        return (self.bitmap[index / 8] & (@as(u8, 1) << @intCast(index % 8))) != 0;
    }

    /// Returns true when the fragment was not previously present.
    pub fn mark(self: *FragmentAssembly, index: u32) bool {
        const mask = @as(u8, 1) << @intCast(index % 8);
        if ((self.bitmap[index / 8] & mask) != 0) return false;
        self.bitmap[index / 8] |= mask;
        if (index == self.first_missing_fragment) {
            while (self.first_missing_fragment < self.total_fragments and self.isReceived(self.first_missing_fragment))
                self.first_missing_fragment += 1;
        }
        return true;
    }

    pub fn deinit(self: *FragmentAssembly, gpa: std.mem.Allocator) void {
        if (self.data.len != 0) gpa.free(self.data);
        if (self.bitmap.len != 0) gpa.free(self.bitmap);
        if (self.inline_qos) |qos_bytes| gpa.free(qos_bytes);
    }

    /// Copy one DATA_FRAG payload into the assembly and mark the fragments it
    /// covers. `fragment_start` is 1-based; the payload holds consecutive
    /// fragments starting there. Returns the number of newly received
    /// fragments. Fragments beyond the payload (a truncated or malformed
    /// datagram) are not marked, so a later retransmission can still complete
    /// the sample.
    pub fn applyFragments(
        self: *FragmentAssembly,
        fragment_start: u32,
        fragments_in_submessage: u16,
        fragment_size: u16,
        payload: []const u8,
    ) u32 {
        if (fragment_size == 0 or self.fragment_size != fragment_size) return 0;
        if (fragment_start == 0 or fragment_start > self.total_fragments) return 0;
        const first: u32 = fragment_start - 1;
        const copy_offset: usize = @as(usize, first) * fragment_size;
        if (copy_offset >= self.sample_size) return 0;
        const copy_len = @min(payload.len, @as(usize, self.sample_size) - copy_offset);
        if (copy_len != 0) {
            @memcpy(self.data[copy_offset .. copy_offset + copy_len], payload[0..copy_len]);
        }
        const covered: usize = if (copy_len == 0)
            0
        else
            (copy_len + fragment_size - 1) / fragment_size;
        var remaining: u16 = @intCast(@min(@as(usize, fragments_in_submessage), covered));
        var index = first;
        var added: u32 = 0;
        while (remaining > 0 and index < self.total_fragments) : ({
            index += 1;
            remaining -= 1;
        }) {
            if (self.mark(index)) added += 1;
        }
        self.received_count += added;
        return added;
    }
};

test "fragment feedback received prefix cache crosses reordered and duplicate fragments" {
    var data: [4]u8 = undefined;
    var bitmap: [1]u8 = .{0};
    var assembly: FragmentAssembly = .{
        .data = &data,
        .bitmap = &bitmap,
        .sample_size = 4,
        .fragment_size = 1,
        .total_fragments = 4,
        .received_count = 0,
        .last_seen_ns = 0,
    };
    try std.testing.expect(assembly.mark(3));
    try std.testing.expect(assembly.mark(1));
    try std.testing.expectEqual(@as(u32, 0), assembly.first_missing_fragment);
    try std.testing.expect(assembly.mark(0));
    try std.testing.expectEqual(@as(u32, 2), assembly.first_missing_fragment);
    try std.testing.expect(assembly.mark(2));
    try std.testing.expectEqual(@as(u32, 4), assembly.first_missing_fragment);
    try std.testing.expect(!assembly.mark(2));
    try std.testing.expectEqual(@as(u32, 4), assembly.first_missing_fragment);
}

test "applyFragments copies and marks contiguous fragments" {
    const gpa = std.testing.allocator;
    const data = try gpa.alloc(u8, 3000);
    defer gpa.free(data);
    const bitmap = try gpa.alloc(u8, 1);
    defer gpa.free(bitmap);
    bitmap[0] = 0;
    var assembly = FragmentAssembly{
        .data = data,
        .bitmap = bitmap,
        .sample_size = 3000,
        .fragment_size = 1024,
        .total_fragments = 3,
        .received_count = 0,
        .last_seen_ns = 0,
    };
    var payload: [3000]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i);
    const added = assembly.applyFragments(1, 3, 1024, &payload);
    try std.testing.expectEqual(@as(u32, 3), added);
    try std.testing.expectEqual(@as(u32, 3), assembly.received_count);
    try std.testing.expectEqualSlices(u8, &payload, assembly.data);
    try std.testing.expect(assembly.isReceived(0));
    try std.testing.expect(assembly.isReceived(2));
}

test "applyFragments marks only fragments covered by the payload" {
    const gpa = std.testing.allocator;
    const data = try gpa.alloc(u8, 3000);
    defer gpa.free(data);
    @memset(data, 0);
    const bitmap = try gpa.alloc(u8, 1);
    defer gpa.free(bitmap);
    bitmap[0] = 0;
    var assembly = FragmentAssembly{
        .data = data,
        .bitmap = bitmap,
        .sample_size = 3000,
        .fragment_size = 1024,
        .total_fragments = 3,
        .received_count = 0,
        .last_seen_ns = 0,
    };
    // Claims three fragments but carries only 1500 bytes: two fragments are
    // covered and the third must stay missing for retransmission.
    var payload: [1500]u8 = undefined;
    @memset(&payload, 0x5a);
    const added = assembly.applyFragments(1, 3, 1024, &payload);
    try std.testing.expectEqual(@as(u32, 2), added);
    try std.testing.expectEqual(@as(u32, 2), assembly.received_count);
    try std.testing.expect(assembly.isReceived(0));
    try std.testing.expect(assembly.isReceived(1));
    try std.testing.expect(!assembly.isReceived(2));
    try std.testing.expectEqualSlices(u8, &payload, assembly.data[0..1500]);
}

test "applyFragments does not double count duplicates or reject bad starts" {
    const gpa = std.testing.allocator;
    const data = try gpa.alloc(u8, 2048);
    defer gpa.free(data);
    const bitmap = try gpa.alloc(u8, 1);
    defer gpa.free(bitmap);
    bitmap[0] = 0;
    var assembly = FragmentAssembly{
        .data = data,
        .bitmap = bitmap,
        .sample_size = 2048,
        .fragment_size = 1024,
        .total_fragments = 2,
        .received_count = 0,
        .last_seen_ns = 0,
    };
    var payload: [1024]u8 = undefined;
    @memset(&payload, 1);
    try std.testing.expectEqual(@as(u32, 1), assembly.applyFragments(1, 1, 1024, &payload));
    try std.testing.expectEqual(@as(u32, 0), assembly.applyFragments(1, 1, 1024, &payload));
    try std.testing.expectEqual(@as(u32, 1), assembly.received_count);
    try std.testing.expectEqual(@as(u32, 0), assembly.applyFragments(0, 1, 1024, &payload));
    try std.testing.expectEqual(@as(u32, 0), assembly.applyFragments(3, 1, 1024, &payload));
    try std.testing.expectEqual(@as(u32, 0), assembly.applyFragments(1, 1, 512, &payload));
}
