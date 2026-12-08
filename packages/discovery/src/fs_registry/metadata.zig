//! Read one fixed metadata record without allocating or mapping a segment.
const std = @import("std");

pub fn read(comptime T: type, path: [*:0]const u8) !?T {
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, @as(c_uint, 0));
    if (fd < 0) return switch (std.c.errno(fd)) {
        .NOENT, .NOTDIR => null,
        .ACCES, .PERM => error.AccessDenied,
        else => error.OpenFailed,
    };
    defer _ = std.c.close(fd);
    var value: T = undefined;
    const bytes = std.mem.asBytes(&value);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const result = std.c.read(fd, bytes[offset..].ptr, bytes.len - offset);
        if (result == 0) return error.InvalidEntry;
        if (result < 0) {
            if (std.c.errno(result) == .INTR) continue;
            return error.ReadFailed;
        }
        offset += @intCast(result);
    }
    return value;
}
