//! Frame payload compression via `vort` LZ4 frames.
//!
//! Compression is opt-in per frame: callers only set the compressed flag when
//! the encoded payload is smaller than the original.

const std = @import("std");
const vort = @import("vort");

pub const threshold_bytes: usize = 256;

pub const Error = error{
    InvalidCompressedPayload,
    OutputTooLarge,
};

/// Returns a compressed payload only when it is smaller than the input.
pub fn compress(allocator: std.mem.Allocator, bytes: []const u8) !?[]u8 {
    if (bytes.len < threshold_bytes) return null;
    const encoded = vort.lz4.encodeFrameAlloc(allocator, bytes) catch return null;
    if (encoded.len >= bytes.len) {
        allocator.free(encoded);
        return null;
    }
    return encoded;
}

pub fn decompress(allocator: std.mem.Allocator, bytes: []const u8, max_output: usize) Error![]u8 {
    return vort.lz4.decodeFrameAllocLimited(allocator, bytes, max_output) catch |err| switch (err) {
        error.OutputLimitExceeded => error.OutputTooLarge,
        else => error.InvalidCompressedPayload,
    };
}

test "compression: repetitive payload shrinks and round-trips" {
    const payload = "commz frame payload " ** 200;
    const compressed = (try compress(std.testing.allocator, payload)) orelse return error.NotCompressed;
    defer std.testing.allocator.free(compressed);
    try std.testing.expect(compressed.len < payload.len);
    const restored = try decompress(std.testing.allocator, compressed, payload.len);
    defer std.testing.allocator.free(restored);
    try std.testing.expectEqualStrings(payload, restored);
}

test "compression: small or incompressible payloads are left alone" {
    try std.testing.expectEqual(@as(?[]u8, null), try compress(std.testing.allocator, "tiny"));
}
