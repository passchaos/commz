const std = @import("std");
const ipc = @import("ipc");
const ddsz = @import("ddsz");

pub const Metadata = struct {
    timestamp_ns: ?u64 = null,
    sequence_number: ?i64 = null,
    publisher_gid: ?[16]u8 = null,
    valid: bool = true,
};

/// A move-only received sample. The payload stays valid across subsequent
/// takes until release. Release every view before destroying its topic.
pub const ReceivedView = struct {
    info: Metadata = .{},
    native: union(enum) {
        local: ipc.shm.topic.Received,
        dds: struct { loan: ddsz.dds.reader.Loan, allocator: std.mem.Allocator },
        borrowed: ddsz.dds.reader.LocalReader.BorrowedSample,
        released,
    } = .released,
    // Inline IPC samples point into subscriber scratch storage. Keep their
    // bytes in the view and compute the slice from the view's final address.
    inline_bytes: [ipc.abi.inline_payload_capacity]u8 = undefined,

    pub fn fromLocal(sample: ipc.shm.topic.Received) ReceivedView {
        var result = ReceivedView{
            .native = .{ .local = sample },
            .info = .{ .timestamp_ns = if (sample.timestamp_ns != 0) sample.timestamp_ns else null },
        };
        if (sample.kind == .inline_payload) @memcpy(result.inline_bytes[0..sample.payload.len], sample.payload);
        return result;
    }

    pub fn payload(self: *const ReceivedView) []const u8 {
        return switch (self.native) {
            .local => |sample| if (sample.kind == .inline_payload) self.inline_bytes[0..sample.payload.len] else sample.payload,
            .dds => |native| native.loan.samples[0].payload,
            .borrowed => |sample| sample.payload,
            .released => &.{},
        };
    }

    pub fn release(self: *ReceivedView) void {
        switch (self.native) {
            .local => |*sample| sample.release(),
            .dds => |*native| native.loan.deinit(native.allocator),
            .borrowed => |*sample| sample.release(),
            .released => return,
        }
        self.native = .released;
    }
};
