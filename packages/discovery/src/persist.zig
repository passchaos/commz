//! Durable registry metadata snapshots.
//!
//! Descriptors/fds cannot be persisted; a loaded snapshot is metadata-only and
//! must be re-registered by a live owner before descriptors can be looked up.

const std = @import("std");
const ipc = @import("ipc");
const registry = @import("registry.zig");
const qos_mod = ipc.core.qos;

pub const magic: u32 = 0x4352_4547; // "CREG"
pub const version: u16 = 2;
pub const max_entries: usize = 1024;
pub const max_file_bytes: usize = 1 << 20;

pub const Error = error{
    OpenFailed,
    ReadFailed,
    WriteFailed,
    TooLarge,
    InvalidMagic,
    VersionMismatch,
    TooManyEntries,
    InvalidName,
    Truncated,
    OutOfMemory,
};

pub fn save(allocator: std.mem.Allocator, path: [:0]const u8, entries: []const registry.Entry) Error!void {
    if (entries.len > max_entries) return error.TooManyEntries;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);

    try appendU32(&out, allocator, magic);
    try appendU16(&out, allocator, version);
    try appendU16(&out, allocator, @intCast(entries.len));
    for (entries) |entry| {
        if (entry.name.len == 0 or entry.name.len > 128) return error.InvalidName;
        try appendU16(&out, allocator, @intCast(entry.name.len));
        try out.appendSlice(allocator, entry.name);
        try appendU32(&out, allocator, entry.segment_id);
        try appendU32(&out, allocator, entry.owner_pid);
        try appendU64(&out, allocator, entry.total_size);
        try appendU64(&out, allocator, entry.block_size);
        try appendU64(&out, allocator, entry.block_count);
        try appendU64(&out, allocator, entry.ring_capacity);
        try appendU64(&out, allocator, entry.generation);
        try appendU32(&out, allocator, entry.max_subscribers);
        try appendU32(&out, allocator, entry.history_depth);
        try out.append(allocator, @intFromEnum(entry.qos.reliability));
        try out.append(allocator, @intFromEnum(entry.qos.history));
        try out.append(allocator, @intFromEnum(entry.qos.durability));
        try out.append(allocator, @intFromEnum(entry.qos.liveliness));
        try out.append(allocator, @intFromEnum(entry.qos.overflow));
        try appendU32(&out, allocator, entry.qos.depth);
        var flags: u8 = 0;
        if (entry.qos.deadline_ns != null) flags |= 1;
        if (entry.qos.lifespan_ns != null) flags |= 2;
        if (entry.qos.liveliness_lease_ns != null) flags |= 4;
        try out.append(allocator, flags);
        try appendU64(&out, allocator, entry.qos.deadline_ns orelse 0);
        try appendU64(&out, allocator, entry.qos.lifespan_ns orelse 0);
        try appendU64(&out, allocator, entry.qos.liveliness_lease_ns orelse 0);
    }
    if (out.items.len > max_file_bytes) return error.TooLarge;

    const temp = try std.fmt.allocPrintSentinel(allocator, "{s}.tmp-{d}-{x}", .{
        path, ipc.platform.pid(), ipc.platform.randomU32(),
    }, 0);
    defer allocator.free(temp);
    const parent = try allocator.dupeZ(u8, std.fs.path.dirname(path) orelse ".");
    defer allocator.free(parent);
    const directory = std.c.open(parent.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (directory < 0) return error.OpenFailed;
    defer _ = std.c.close(directory);
    const fd = std.c.open(temp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c_int, 0o644));
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    errdefer _ = std.c.unlink(temp.ptr);

    var offset: usize = 0;
    while (offset < out.items.len) {
        const written = std.c.write(fd, out.items[offset..].ptr, out.items.len - offset);
        if (written < 0 and std.posix.errno(written) == .INTR) continue;
        if (written <= 0) return error.WriteFailed;
        offset += @intCast(written);
    }
    if (std.c.fsync(fd) != 0) return error.WriteFailed;
    if (std.c.rename(temp.ptr, path.ptr) != 0) return error.WriteFailed;
    if (std.c.fsync(directory) != 0) return error.WriteFailed;
}

pub fn load(allocator: std.mem.Allocator, path: [:0]const u8) Error![]registry.Entry {
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);

    const bytes = try allocator.alloc(u8, max_file_bytes);
    defer allocator.free(bytes);
    var total: usize = 0;
    while (total < bytes.len) {
        const read_count = std.c.read(fd, bytes[total..].ptr, bytes.len - total);
        if (read_count < 0) return error.ReadFailed;
        if (read_count == 0) break;
        total += @intCast(read_count);
    }
    if (total == max_file_bytes) return error.TooLarge;

    var reader = Reader{ .bytes = bytes[0..total] };
    if (try reader.readU32() != magic) return error.InvalidMagic;
    if (try reader.readU16() != version) return error.VersionMismatch;
    const count = try reader.readU16();
    if (count > max_entries) return error.TooManyEntries;

    const entries = try allocator.alloc(registry.Entry, count);
    var created: usize = 0;
    errdefer {
        for (entries[0..created]) |entry| allocator.free(entry.name);
        allocator.free(entries);
    }
    while (created < count) : (created += 1) {
        const name_len = try reader.readU16();
        if (name_len == 0 or name_len > 128) return error.InvalidName;
        const name = try allocator.dupe(u8, try reader.readBytes(name_len));
        errdefer allocator.free(name);
        const segment_id = try reader.readU32();
        const owner_pid = try reader.readU32();
        const total_size = try reader.readU64();
        const block_size = try reader.readU64();
        const block_count = try reader.readU64();
        const ring_capacity = try reader.readU64();
        const generation = try reader.readU64();
        const max_subscribers = try reader.readU32();
        const history_depth = try reader.readU32();
        const reliability: qos_mod.Reliability = std.enums.fromInt(qos_mod.Reliability, try reader.readByte()) orelse return error.InvalidMagic;
        const history: qos_mod.History = std.enums.fromInt(qos_mod.History, try reader.readByte()) orelse return error.InvalidMagic;
        const durability: qos_mod.Durability = std.enums.fromInt(qos_mod.Durability, try reader.readByte()) orelse return error.InvalidMagic;
        const liveliness: qos_mod.Liveliness = std.enums.fromInt(qos_mod.Liveliness, try reader.readByte()) orelse return error.InvalidMagic;
        const overflow: qos_mod.OverflowPolicy = std.enums.fromInt(qos_mod.OverflowPolicy, try reader.readByte()) orelse return error.InvalidMagic;
        const depth = try reader.readU32();
        const flags = try reader.readByte();
        const deadline_ns = try reader.readU64();
        const lifespan_ns = try reader.readU64();
        const lease_ns = try reader.readU64();

        entries[created] = .{
            .name = name,
            .segment_id = segment_id,
            .owner_pid = owner_pid,
            .total_size = total_size,
            .block_size = block_size,
            .block_count = block_count,
            .ring_capacity = ring_capacity,
            .generation = generation,
            .max_subscribers = max_subscribers,
            .history_depth = history_depth,
            .qos = .{
                .reliability = reliability,
                .history = history,
                .durability = durability,
                .liveliness = liveliness,
                .overflow = overflow,
                .depth = depth,
                .deadline_ns = if (flags & 1 != 0) deadline_ns else null,
                .lifespan_ns = if (flags & 2 != 0) lifespan_ns else null,
                .liveliness_lease_ns = if (flags & 4 != 0) lease_ns else null,
            },
        };
    }
    return entries;
}

fn appendU16(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u16) !void {
    try out.append(allocator, @intCast(value >> 8));
    try out.append(allocator, @intCast(value & 0xFF));
}

fn appendU32(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u32) !void {
    try out.append(allocator, @intCast((value >> 24) & 0xFF));
    try out.append(allocator, @intCast((value >> 16) & 0xFF));
    try out.append(allocator, @intCast((value >> 8) & 0xFF));
    try out.append(allocator, @intCast(value & 0xFF));
}

fn appendU64(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u64) !void {
    var index: usize = 8;
    while (index > 0) {
        index -= 1;
        try out.append(allocator, @intCast((value >> @intCast(index * 8)) & 0xFF));
    }
}

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn readByte(self: *Reader) Error!u8 {
        if (self.pos + 1 > self.bytes.len) return error.Truncated;
        const value = self.bytes[self.pos];
        self.pos += 1;
        return value;
    }

    fn readU16(self: *Reader) Error!u16 {
        const data = try self.readBytes(2);
        return std.mem.readInt(u16, data[0..2], .big);
    }

    fn readU32(self: *Reader) Error!u32 {
        const data = try self.readBytes(4);
        return std.mem.readInt(u32, data[0..4], .big);
    }

    fn readU64(self: *Reader) Error!u64 {
        const data = try self.readBytes(8);
        return std.mem.readInt(u64, data[0..8], .big);
    }

    fn readBytes(self: *Reader, count: usize) Error![]const u8 {
        if (self.pos + count > self.bytes.len) return error.Truncated;
        const result = self.bytes[self.pos .. self.pos + count];
        self.pos += count;
        return result;
    }
};

test "persist: registry snapshot round trip" {
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrintZ(path_buffer[0..], "/tmp/commz-registry-{d}.bin", .{std.c.getpid()});
    defer _ = std.c.unlink(path.ptr);

    var source = registry.Registry.init(std.testing.allocator);
    defer source.deinit();
    const entry = registry.Entry{
        .name = "camera/front",
        .segment_id = 42,
        .owner_pid = 123,
        .total_size = 4096,
        .block_size = 1024,
        .block_count = 4,
        .ring_capacity = 4,
        .generation = 7,
        .qos = .{ .reliability = .best_effort, .history = .keep_last, .depth = 8, .lifespan_ns = 1000 },
    };
    try source.register(entry);

    const snapshot = source.entries.items;
    try save(std.testing.allocator, path, snapshot);

    const loaded = try load(std.testing.allocator, path);
    defer {
        for (loaded) |item| std.testing.allocator.free(item.name);
        std.testing.allocator.free(loaded);
    }
    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    try std.testing.expectEqualStrings("camera/front", loaded[0].name);
    try std.testing.expectEqual(@as(u32, 42), loaded[0].segment_id);
    try std.testing.expectEqual(@as(u64, 7), loaded[0].generation);
    try std.testing.expectEqual(@as(u32, 8), loaded[0].qos.depth);
    try std.testing.expectEqual(@as(?u64, 1000), loaded[0].qos.lifespan_ns);
}

test "persist: hostile snapshots are rejected" {
    var path_buffer: [128]u8 = undefined;
    const path = try std.fmt.bufPrintZ(path_buffer[0..], "/tmp/commz-registry-bad-{d}.bin", .{std.c.getpid()});
    defer _ = std.c.unlink(path.ptr);

    const fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, @as(c_int, 0o644));
    try std.testing.expect(fd >= 0);
    _ = std.c.write(fd, "bad", 3);
    _ = std.c.close(fd);

    try std.testing.expectError(error.Truncated, load(std.testing.allocator, path));
}
