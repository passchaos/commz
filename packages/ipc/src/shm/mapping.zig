//! mmap footprint accounting, including the host's page rounding.
const std = @import("std");
pub const Error = error{ SegmentTooLarge, InvalidConfiguration };

pub fn roundedSize(length: u64, page_size: u64) Error!u64 {
    if (page_size == 0 or !std.math.isPowerOfTwo(page_size)) return error.InvalidConfiguration;
    const padded = std.math.add(u64, length, page_size - 1) catch return error.SegmentTooLarge;
    return padded & ~(page_size - 1);
}

pub fn systemSize(length: u64) Error!u64 {
    return roundedSize(length, std.heap.pageSize());
}

test "mapping: footprint includes 4K 16K and 64K pages without overflow" {
    try std.testing.expectEqual(@as(u64, 8192), try roundedSize(8192, 4096));
    try std.testing.expectEqual(@as(u64, 16384), try roundedSize(8192, 16384));
    try std.testing.expectEqual(@as(u64, 65536), try roundedSize(8192, 65536));
    try std.testing.expectEqual(@as(u64, 131072), try roundedSize(65537, 65536));
    try std.testing.expectError(error.SegmentTooLarge, roundedSize(std.math.maxInt(u64), 65536));
    try std.testing.expectError(error.InvalidConfiguration, roundedSize(1, 3));
    try std.testing.expectEqual(@as(u64, std.heap.pageSize()), try systemSize(1));
}
