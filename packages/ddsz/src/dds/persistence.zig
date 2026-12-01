//! Disk-backed durability for TRANSIENT and PERSISTENT writers.
//!
//! Each writer owns an append-only log named after its RTPS GUID below the
//! configured persistence directory. A record carries the sequence number,
//! source timestamp, inline QoS (dispose/unregister status) and the serialized
//! payload, so recreating the same writer under the same pinned participant
//! GUID prefix restores its history and sequence numbers across restarts.
//! Every record carries a CRC; a torn tail is truncated on the next open.
//!
//! Only reliable writers keep history, so persistence is limited to reliable
//! TRANSIENT/PERSISTENT writers (the same operating point as the OMG
//! Persistence Service).

const std = @import("std");
const types = @import("../rtps/types.zig");
const sample_mod = @import("sample.zig");
const linux = std.os.linux;

pub const Error = error{
    OpenFailed,
    ReadFailed,
    WriteFailed,
    InvalidPath,
    RecordTooLarge,
    OutOfMemory,
};

const file_magic = "DDSZPLOG";
const file_version: u16 = 1;
const file_header_size: usize = 16;
const record_header_size: usize = 8;
/// kind u8, flags u8, reserved u16, sn i64, sec i32, fraction u32, qos len
/// u32, payload len u32.
const record_fixed_size: usize = 28;
const kind_sample: u8 = 1;
const flag_key: u8 = 1;

/// Owned record returned by `Log.replay`.
pub const OwnedRecord = struct {
    sn: i64,
    timestamp: types.Timestamp,
    key: bool,
    inline_qos: []u8,
    payload: []u8,

    pub fn deinit(self: *OwnedRecord, gpa: std.mem.Allocator) void {
        if (self.inline_qos.len != 0) gpa.free(self.inline_qos);
        if (self.payload.len != 0) gpa.free(self.payload);
        self.inline_qos = &.{};
        self.payload = &.{};
    }
};

/// Build `<dir>/<32 hex guid>.log` into `buf` (NUL terminated). Returns the
/// slice without the terminator.
pub fn writePath(buf: []u8, dir: []const u8, guid: types.Guid) ?[]u8 {
    const needed = dir.len + 1 + 32 + 4 + 1;
    if (needed > buf.len) return null;
    @memcpy(buf[0..dir.len], dir);
    var pos = dir.len;
    if (pos == 0 or buf[pos - 1] != '/') {
        buf[pos] = '/';
        pos += 1;
    }
    const hex = "0123456789abcdef";
    const bytes = std.mem.asBytes(&guid);
    for (bytes) |byte| {
        buf[pos] = hex[byte >> 4];
        buf[pos + 1] = hex[byte & 0x0f];
        pos += 2;
    }
    @memcpy(buf[pos..][0..4], ".log");
    pos += 4;
    buf[pos] = 0;
    return buf[0..pos];
}

/// Create the persistence directory when missing. Existing directories are
/// accepted.
pub fn ensureDir(dir: []const u8) Error!void {
    if (dir.len == 0 or dir.len >= 4000) return error.InvalidPath;
    var buf: [4096:0]u8 = undefined;
    @memcpy(buf[0..dir.len], dir);
    buf[dir.len] = 0;
    const rc = linux.mkdir(&buf, 0o755);
    const err = linux.errno(rc);
    if (err == .SUCCESS or err == .EXIST) return;
    return error.OpenFailed;
}

/// Append-only per-writer log.
pub const Log = struct {
    gpa: std.mem.Allocator,
    fd: i32 = -1,
    path_buf: [4096]u8 = undefined,
    path_len: usize = 0,
    max_record_bytes: usize,
    fsync_each: bool,
    /// Offset of the next record (the file header is the first 16 bytes).
    offset: usize = file_header_size,
    last_sn: i64 = 0,
    appended: u64 = 0,

    pub fn open(
        gpa: std.mem.Allocator,
        dir: []const u8,
        guid: types.Guid,
        max_record_bytes: usize,
        fsync_each: bool,
    ) Error!*Log {
        const log = try gpa.create(Log);
        errdefer gpa.destroy(log);
        log.* = .{
            .gpa = gpa,
            .max_record_bytes = max_record_bytes,
            .fsync_each = fsync_each,
        };
        const path = writePath(&log.path_buf, dir, guid) orelse return error.InvalidPath;
        log.path_len = path.len;
        const path_z: [*:0]const u8 = @ptrCast(&log.path_buf);
        const rc = linux.open(path_z, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
        if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
        log.fd = @intCast(rc);
        errdefer _ = linux.close(log.fd);
        try log.prepare();
        return log;
    }

    /// Close the log, compacting it when the append-only file has grown well
    /// beyond the live history.
    pub fn close(self: *Log, live: []const sample_mod.Sample) void {
        if (self.fd < 0) return;
        if (self.appended != 0) {
            var live_bytes: usize = 0;
            for (live) |sample| {
                const qos_len = if (sample.inline_qos) |qos_bytes| qos_bytes.len else 0;
                live_bytes += record_header_size + record_fixed_size + qos_len + sample.payload.len;
            }
            if (self.offset > 64 * 1024 and self.offset > live_bytes * 4) {
                self.compact(live) catch {};
            }
            _ = linux.fsync(self.fd);
        }
        _ = linux.close(self.fd);
        self.fd = -1;
    }

    /// Read every valid record. Records are owned by the caller.
    pub fn replay(
        self: *Log,
        gpa: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(OwnedRecord),
    ) Error!void {
        var offset: usize = file_header_size;
        while (offset + record_header_size <= self.offset) {
            var header: [record_header_size]u8 = undefined;
            if (!try self.readExact(offset, &header)) break;
            const rec_len: usize = @intCast(std.mem.readInt(u32, header[0..4], .little));
            if (rec_len < record_fixed_size or rec_len > self.max_record_bytes) break;
            if (offset + record_header_size + rec_len > self.offset) break;
            const buf = gpa.alloc(u8, @intCast(rec_len)) catch return error.OutOfMemory;
            defer gpa.free(buf);
            if (!try self.readExact(offset + record_header_size, buf)) break;
            if (std.mem.readInt(u32, header[4..8], .little) != std.hash.Crc32.hash(buf)) break;
            const qos_len: usize = @intCast(std.mem.readInt(u32, buf[20..][0..4], .little));
            const payload_len: usize = @intCast(std.mem.readInt(u32, buf[24..][0..4], .little));
            if (record_fixed_size + qos_len + payload_len != buf.len) break;
            const qos_copy = gpa.dupe(u8, buf[record_fixed_size..][0..qos_len]) catch
                return error.OutOfMemory;
            const payload_copy = gpa.dupe(u8, buf[record_fixed_size + qos_len ..][0..payload_len]) catch {
                gpa.free(qos_copy);
                return error.OutOfMemory;
            };
            out.append(gpa, .{
                .sn = std.mem.readInt(i64, buf[4..][0..8], .little),
                .timestamp = .{
                    .seconds = std.mem.readInt(i32, buf[12..][0..4], .little),
                    .fraction = std.mem.readInt(u32, buf[16..][0..4], .little),
                },
                .key = (buf[1] & flag_key) != 0,
                .inline_qos = qos_copy,
                .payload = payload_copy,
            }) catch {
                gpa.free(qos_copy);
                gpa.free(payload_copy);
                return error.OutOfMemory;
            };
            offset += record_header_size + rec_len;
        }
    }

    /// Append one history sample. The caller must hold the writer mutex.
    pub fn append(self: *Log, sample: sample_mod.Sample) Error!void {
        const qos = sample.inline_qos orelse &.{};
        const rec_len = record_fixed_size + qos.len + sample.payload.len;
        if (rec_len > self.max_record_bytes) return error.RecordTooLarge;
        var fixed: [record_fixed_size]u8 = undefined;
        fixed[0] = kind_sample;
        fixed[1] = if (sample.key) flag_key else 0;
        fixed[2] = 0;
        fixed[3] = 0;
        std.mem.writeInt(i64, fixed[4..][0..8], sample.sn.toI64(), .little);
        std.mem.writeInt(i32, fixed[12..][0..4], sample.timestamp.seconds, .little);
        std.mem.writeInt(u32, fixed[16..][0..4], sample.timestamp.fraction, .little);
        std.mem.writeInt(u32, fixed[20..][0..4], @intCast(qos.len), .little);
        std.mem.writeInt(u32, fixed[24..][0..4], @intCast(sample.payload.len), .little);
        var crc = std.hash.Crc32.init();
        crc.update(&fixed);
        crc.update(qos);
        crc.update(sample.payload);
        var header: [record_header_size]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], @intCast(rec_len), .little);
        std.mem.writeInt(u32, header[4..8], crc.final(), .little);
        const iovs = [4]std.posix.iovec_const{
            .{ .base = &header, .len = header.len },
            .{ .base = &fixed, .len = fixed.len },
            .{ .base = qos.ptr, .len = qos.len },
            .{ .base = sample.payload.ptr, .len = sample.payload.len },
        };
        const written = linux.pwritev(self.fd, &iovs, iovs.len, @intCast(self.offset));
        if (linux.errno(written) != .SUCCESS or
            written != record_header_size + rec_len) return error.WriteFailed;
        self.offset += record_header_size + rec_len;
        self.last_sn = sample.sn.toI64();
        self.appended += 1;
        if (self.fsync_each) _ = linux.fsync(self.fd);
    }

    /// Rewrite the file with exactly `live` (compaction after replay).
    pub fn compact(self: *Log, live: []const sample_mod.Sample) Error!void {
        if (linux.errno(linux.ftruncate(self.fd, 0)) != .SUCCESS) return error.WriteFailed;
        self.offset = 0;
        try self.writeHeader();
        self.offset = file_header_size;
        for (live) |sample| try self.append(sample);
        _ = linux.fsync(self.fd);
    }

    fn prepare(self: *Log) Error!void {
        const size_rc = linux.lseek(self.fd, 0, linux.SEEK.END);
        if (linux.errno(size_rc) != .SUCCESS) return error.ReadFailed;
        const size: usize = @intCast(size_rc);
        if (size < file_header_size) {
            try self.reset();
            return;
        }
        var header: [file_header_size]u8 = undefined;
        if (!try self.readExact(0, &header)) {
            try self.reset();
            return;
        }
        if (!std.mem.eql(u8, header[0..8], file_magic) or
            std.mem.readInt(u16, header[8..10], .little) != file_version or
            std.mem.readInt(u32, header[12..16], .little) != std.hash.Crc32.hash(header[0..12]))
        {
            try self.reset();
            return;
        }
        var offset: usize = file_header_size;
        var last_sn: i64 = 0;
        while (offset + record_header_size <= size) {
            var rec_header: [record_header_size]u8 = undefined;
            if (!try self.readExact(offset, &rec_header)) break;
            const rec_len: usize = @intCast(std.mem.readInt(u32, rec_header[0..4], .little));
            if (rec_len < record_fixed_size or rec_len > self.max_record_bytes) break;
            if (offset + record_header_size + rec_len > size) break;
            const buf = self.gpa.alloc(u8, @intCast(rec_len)) catch return error.OutOfMemory;
            defer self.gpa.free(buf);
            if (!try self.readExact(offset + record_header_size, buf)) break;
            if (std.mem.readInt(u32, rec_header[4..8], .little) != std.hash.Crc32.hash(buf)) break;
            last_sn = std.mem.readInt(i64, buf[4..][0..8], .little);
            offset += record_header_size + rec_len;
        }
        if (offset != size) _ = linux.ftruncate(self.fd, @intCast(offset));
        self.offset = offset;
        self.last_sn = last_sn;
    }

    fn reset(self: *Log) Error!void {
        if (linux.errno(linux.ftruncate(self.fd, 0)) != .SUCCESS) return error.WriteFailed;
        self.offset = 0;
        self.last_sn = 0;
        try self.writeHeader();
        self.offset = file_header_size;
    }

    fn writeHeader(self: *Log) Error!void {
        var header: [file_header_size]u8 = undefined;
        @memcpy(header[0..8], file_magic);
        std.mem.writeInt(u16, header[8..10], file_version, .little);
        std.mem.writeInt(u16, header[10..12], 0, .little);
        std.mem.writeInt(u32, header[12..16], std.hash.Crc32.hash(header[0..12]), .little);
        if (!try self.writeExact(0, &header)) return error.WriteFailed;
    }

    fn readExact(self: *Log, offset: usize, buf: []u8) Error!bool {
        var done: usize = 0;
        while (done < buf.len) {
            const rc = linux.pread(self.fd, buf[done..].ptr, buf.len - done, @intCast(offset + done));
            if (linux.errno(rc) != .SUCCESS) return error.ReadFailed;
            const got: usize = @intCast(rc);
            if (got == 0) return false;
            done += got;
        }
        return true;
    }

    fn writeExact(self: *Log, offset: usize, buf: []const u8) Error!bool {
        var done: usize = 0;
        while (done < buf.len) {
            const rc = linux.pwrite(self.fd, buf[done..].ptr, buf.len - done, @intCast(offset + done));
            if (linux.errno(rc) != .SUCCESS) return error.WriteFailed;
            const wrote: usize = @intCast(rc);
            if (wrote == 0) return false;
            done += wrote;
        }
        return true;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn tempDirPath(buf: []u8) ![]const u8 {
    var seed: [8]u8 = undefined;
    _ = linux.getrandom(&seed, seed.len, 0);
    const value = std.mem.readInt(u64, &seed, .little);
    return std.fmt.bufPrint(buf, "/tmp/ddsz-persist-{d}-{x}", .{ linux.getpid(), value });
}

test "persistence: records round-trip and replay" {
    var dir_buf: [128]u8 = undefined;
    const dir = try tempDirPath(&dir_buf);
    dir_buf[dir.len] = 0;
    try ensureDir(dir);
    defer _ = linux.rmdir(@ptrCast(&dir_buf));

    const guid = types.Guid.init(.{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } }, types.EntityId.userWriter(1, false));
    var path_buf: [256]u8 = undefined;
    const path = writePath(&path_buf, dir, guid).?;
    defer _ = linux.unlink(@ptrCast(&path_buf));

    var log = try Log.open(testing.allocator, dir, guid, 1024 * 1024, false);
    const payload1 = [_]u8{ 0, 1, 0, 0, 42, 43 };
    const qos1 = [_]u8{ 1, 2, 3, 4 };
    try log.append(.{
        .sn = types.SequenceNumber.fromI64(1),
        .payload = @constCast(&payload1),
        .inline_qos = @constCast(&qos1),
        .timestamp = .{ .seconds = 1234, .fraction = 5678 },
    });
    const payload2 = [_]u8{ 9, 9, 9 };
    try log.append(.{
        .sn = types.SequenceNumber.fromI64(2),
        .payload = @constCast(&payload2),
        .key = true,
        .timestamp = .{ .seconds = 1235, .fraction = 1 },
    });
    try testing.expectEqual(@as(i64, 2), log.last_sn);
    log.close(&.{});
    testing.allocator.destroy(log);

    var reopened = try Log.open(testing.allocator, dir, guid, 1024 * 1024, false);
    defer {
        reopened.close(&.{});
        testing.allocator.destroy(reopened);
    }
    try testing.expectEqual(@as(i64, 2), reopened.last_sn);
    var records: std.ArrayListUnmanaged(OwnedRecord) = .empty;
    defer {
        for (records.items) |*record| record.deinit(testing.allocator);
        records.deinit(testing.allocator);
    }
    try reopened.replay(testing.allocator, &records);
    try testing.expectEqual(@as(usize, 2), records.items.len);
    try testing.expectEqual(@as(i64, 1), records.items[0].sn);
    try testing.expectEqualSlices(u8, &payload1, records.items[0].payload);
    try testing.expectEqualSlices(u8, &qos1, records.items[0].inline_qos);
    try testing.expectEqual(@as(i32, 1234), records.items[0].timestamp.seconds);
    try testing.expect(!records.items[0].key);
    try testing.expectEqual(@as(i64, 2), records.items[1].sn);
    try testing.expect(records.items[1].key);
    try testing.expectEqualSlices(u8, &payload2, records.items[1].payload);
    _ = path;
}

test "persistence: a torn tail is truncated on open" {
    var dir_buf: [128]u8 = undefined;
    const dir = try tempDirPath(&dir_buf);
    dir_buf[dir.len] = 0;
    try ensureDir(dir);
    defer _ = linux.rmdir(@ptrCast(&dir_buf));

    const guid = types.Guid.init(.{ .bytes = .{ 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9 } }, types.EntityId.userWriter(2, false));
    var path_buf: [256]u8 = undefined;
    _ = writePath(&path_buf, dir, guid).?;
    defer _ = linux.unlink(@ptrCast(&path_buf));

    var log = try Log.open(testing.allocator, dir, guid, 1024 * 1024, false);
    const payload = [_]u8{ 1, 2, 3 };
    try log.append(.{
        .sn = types.SequenceNumber.fromI64(7),
        .payload = @constCast(&payload),
        .timestamp = .{ .seconds = 1, .fraction = 0 },
    });
    log.close(&.{});
    testing.allocator.destroy(log);

    // Append a partial record header (a torn write).
    const fd_rc = linux.open(@ptrCast(&path_buf), .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    try testing.expectEqual(.SUCCESS, linux.errno(fd_rc));
    const fd: i32 = @intCast(fd_rc);
    _ = linux.lseek(fd, 0, linux.SEEK.END);
    const torn = [_]u8{ 0xff, 0xff };
    _ = linux.write(fd, &torn, torn.len);
    _ = linux.close(fd);

    var reopened = try Log.open(testing.allocator, dir, guid, 1024 * 1024, false);
    defer {
        reopened.close(&.{});
        testing.allocator.destroy(reopened);
    }
    try testing.expectEqual(@as(i64, 7), reopened.last_sn);
    var records: std.ArrayListUnmanaged(OwnedRecord) = .empty;
    defer {
        for (records.items) |*record| record.deinit(testing.allocator);
        records.deinit(testing.allocator);
    }
    try reopened.replay(testing.allocator, &records);
    try testing.expectEqual(@as(usize, 1), records.items.len);
    try testing.expectEqual(@as(i64, 7), records.items[0].sn);
}

test "persistence: close compacts a log that outgrew the live history" {
    var dir_buf: [128]u8 = undefined;
    const dir = try tempDirPath(&dir_buf);
    dir_buf[dir.len] = 0;
    try ensureDir(dir);
    defer _ = linux.rmdir(@ptrCast(&dir_buf));

    const guid = types.Guid.init(.{ .bytes = .{ 3, 1, 4, 1, 5, 9, 2, 6, 5, 3, 5, 8 } }, types.EntityId.userWriter(3, false));
    var path_buf: [256]u8 = undefined;
    _ = writePath(&path_buf, dir, guid).?;
    defer _ = linux.unlink(@ptrCast(&path_buf));

    const sample_count = 20;
    const payload_len = 10 * 1024;
    var payloads: [sample_count][]u8 = undefined;
    for (&payloads) |*payload| {
        payload.* = try testing.allocator.alloc(u8, payload_len);
        @memset(payload.*, 0x5a);
    }
    defer for (payloads) |payload| testing.allocator.free(payload);

    const log = try Log.open(testing.allocator, dir, guid, 64 * 1024, false);
    var samples: [sample_count]sample_mod.Sample = undefined;
    for (&samples, 0..) |*sample, index| {
        sample.* = .{
            .sn = types.SequenceNumber.fromI64(@intCast(index + 1)),
            .payload = payloads[index],
            .timestamp = .{ .seconds = @intCast(index), .fraction = 0 },
        };
        try log.append(sample.*);
    }
    try testing.expect(log.offset > 64 * 1024);
    log.close(samples[sample_count - 2 ..]);
    testing.allocator.destroy(log);

    var reopened = try Log.open(testing.allocator, dir, guid, 64 * 1024, false);
    defer {
        reopened.close(&.{});
        testing.allocator.destroy(reopened);
    }
    try testing.expect(reopened.offset < 64 * 1024);
    try testing.expectEqual(@as(i64, 20), reopened.last_sn);
    var records: std.ArrayListUnmanaged(OwnedRecord) = .empty;
    defer {
        for (records.items) |*record| record.deinit(testing.allocator);
        records.deinit(testing.allocator);
    }
    try reopened.replay(testing.allocator, &records);
    try testing.expectEqual(@as(usize, 2), records.items.len);
    try testing.expectEqual(@as(i64, 19), records.items[0].sn);
    try testing.expectEqual(@as(i64, 20), records.items[1].sn);
    try testing.expectEqualSlices(u8, payloads[18], records.items[0].payload);
}

test "fuzz: random persistence logs do not panic" {
    var dir_buf: [128]u8 = undefined;
    const dir = try tempDirPath(&dir_buf);
    dir_buf[dir.len] = 0;
    try ensureDir(dir);
    defer _ = linux.rmdir(@ptrCast(&dir_buf));

    const guid = types.Guid.init(.{ .bytes = .{ 2, 7, 1, 8, 2, 8, 1, 8, 2, 8, 4, 5 } }, types.EntityId.userWriter(4, false));
    var path_buf: [256]u8 = undefined;
    _ = writePath(&path_buf, dir, guid).?;
    defer _ = linux.unlink(@ptrCast(&path_buf));

    var prng = std.Random.DefaultPrng.init(0x5eed_109);
    const random = prng.random();
    var data: [4096]u8 = undefined;
    var iteration: usize = 0;
    while (iteration < 64) : (iteration += 1) {
        const len = random.intRangeAtMost(usize, 0, data.len);
        random.bytes(data[0..len]);
        const fd_rc = linux.open(@ptrCast(&path_buf), .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .TRUNC = true }, 0o600);
        try testing.expectEqual(.SUCCESS, linux.errno(fd_rc));
        const fd: i32 = @intCast(fd_rc);
        if (len != 0) _ = linux.write(fd, data[0..len].ptr, len);
        _ = linux.close(fd);

        const log = try Log.open(testing.allocator, dir, guid, 4096, false);
        var records: std.ArrayListUnmanaged(OwnedRecord) = .empty;
        for (records.items) |*record| record.deinit(testing.allocator);
        records.deinit(testing.allocator);
        records = .empty;
        try log.replay(testing.allocator, &records);
        for (records.items) |*record| record.deinit(testing.allocator);
        records.deinit(testing.allocator);
        try testing.expect(log.offset <= len + 16);
        log.close(&.{});
        testing.allocator.destroy(log);
    }
}
