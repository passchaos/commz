//! Same-host DDS user-data acceleration over the shared-memory IPC package.
//!
//! Writers publish an envelope (sample identity, source timestamp, inline QoS
//! and payload) into a per-topic IPC topic. Local readers poll the topic and
//! enqueue the payload directly, bypassing the UDP/TCP RTPS data path. Remote
//! peers still use normal RTPS. Both ends must enable `Config.local_ipc`.
const std = @import("std");
const ipc = @import("ipc");
const discovery = @import("discovery");
const types = @import("rtps/types.zig");
const qos_mod = @import("dds/qos.zig");
const reader_mod = @import("dds/reader.zig");
const writer_mod = @import("dds/writer.zig");
const parameter = @import("rtps/parameter.zig");

const LocalReader = reader_mod.LocalReader;
const LocalWriter = writer_mod.LocalWriter;

const magic: u32 = 0x43445A31; // "CDZ1"
const version: u16 = 1;
const header_len: usize = 56;

const ReaderSlot = struct {
    reader: *LocalReader,
    subscriber: ipc.shm.topic.Subscriber,
};

const Entry = struct {
    topic: *ipc.shm.topic.Topic,
    type_name: []const u8,
    reader_slots: std.ArrayListUnmanaged(ReaderSlot) = .empty,
    degraded: bool = false,
};

pub const Bus = struct {
    allocator: std.mem.Allocator,
    domain_id: u32,
    registry: discovery.fs_registry.Registry,
    registry_dir: []u8,
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    mutex: std.atomic.Mutex = .unlocked,
    /// Samples published into local IPC topics.
    published: u64 = 0,
    /// Samples delivered to local readers through IPC.
    received: u64 = 0,

    pub fn create(allocator: std.mem.Allocator, domain_id: u32, registry_dir: ?[]const u8) !*Bus {
        const dir = if (registry_dir) |value|
            try allocator.dupe(u8, value)
        else
            try std.fmt.allocPrint(allocator, "/tmp/commz-ddsz-{d}-{d}", .{
                std.os.linux.getuid(),
                domain_id,
            });
        errdefer allocator.free(dir);
        const bus = try allocator.create(Bus);
        bus.* = .{
            .allocator = allocator,
            .domain_id = domain_id,
            .registry = discovery.fs_registry.Registry.init(allocator, dir),
            .registry_dir = dir,
        };
        return bus;
    }

    pub fn deinit(self: *Bus) void {
        var iterator = self.entries.iterator();
        while (iterator.next()) |map_entry| {
            const entry = map_entry.value_ptr.*;
            for (entry.reader_slots.items) |*slot| slot.subscriber.deinit();
            entry.reader_slots.deinit(self.allocator);
            entry.topic.deinit();
            self.allocator.free(entry.type_name);
            self.allocator.destroy(entry);
            self.allocator.free(map_entry.key_ptr.*);
        }
        self.entries.deinit(self.allocator);
        self.allocator.free(self.registry_dir);
        self.allocator.destroy(self);
    }

    fn lock(self: *Bus) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn registerWriter(self: *Bus, writer: *LocalWriter) void {
        _ = self.ensureEntry(writer.topic_name, writer.type_name, mapWriterQos(writer.qos), writer.type_max_size) catch return;
    }

    pub fn registerReader(self: *Bus, reader: *LocalReader) void {
        const entry = self.ensureEntry(reader.topic_name, reader.type_name, mapReaderQos(reader.qos), 0) catch return;
        var subscriber = entry.topic.subscribe() catch {
            entry.degraded = true;
            return;
        };
        self.lock();
        defer self.mutex.unlock();
        entry.reader_slots.append(self.allocator, .{ .reader = reader, .subscriber = subscriber }) catch {
            subscriber.deinit();
            entry.degraded = true;
        };
    }

    pub fn unregisterReader(self: *Bus, reader: *LocalReader) void {
        self.lock();
        defer self.mutex.unlock();
        const entry = self.entries.get(reader.topic_name) orelse return;
        for (entry.reader_slots.items, 0..) |*slot, index| {
            if (slot.reader != reader) continue;
            slot.subscriber.deinit();
            _ = entry.reader_slots.swapRemove(index);
            return;
        }
    }

    fn ensureEntry(
        self: *Bus,
        topic_name: []const u8,
        type_name: []const u8,
        qos: ipc.core.qos.Qos,
        max_payload: u32,
    ) !*Entry {
        self.lock();
        if (self.entries.get(topic_name)) |entry| {
            self.mutex.unlock();
            if (!std.mem.eql(u8, entry.type_name, type_name)) return error.TypeMismatch;
            return entry;
        }
        self.mutex.unlock();

        const hash = std.hash.Wyhash.hash(0, topic_name) ^ std.hash.Wyhash.hash(0, type_name);
        const ipc_name = try std.fmt.allocPrint(self.allocator, "ddsz_{d}_{x}", .{ self.domain_id, hash });
        defer self.allocator.free(ipc_name);

        const block_size: u64 = @max(@as(u64, 4096), @as(u64, max_payload) + header_len + 256);
        const depth: u64 = @max(@as(u64, qos.depth), 8);
        const opened = self.registry.createOrOpen(ipc_name, .{
            .name = ipc_name,
            .block_size = block_size,
            .block_count = depth * 2,
            .ring_capacity = depth * 2,
            .qos = qos,
            .max_subscribers = 8,
            .subscriber_overflow = .drop_oldest,
        }) catch return error.LocalIpcUnavailable;

        const entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(entry);
        const key = try self.allocator.dupe(u8, topic_name);
        errdefer self.allocator.free(key);
        const type_copy = try self.allocator.dupe(u8, type_name);
        errdefer self.allocator.free(type_copy);
        entry.* = .{
            .topic = opened.topic,
            .type_name = type_copy,
        };
        self.lock();
        defer self.mutex.unlock();
        if (self.entries.get(topic_name)) |existing| {
            // Another thread won the race; drop the duplicate.
            entry.topic.deinit();
            self.allocator.free(entry.type_name);
            self.allocator.destroy(entry);
            self.allocator.free(key);
            return existing;
        }
        self.entries.put(self.allocator, key, entry) catch |err| {
            entry.topic.deinit();
            self.allocator.free(entry.type_name);
            self.allocator.destroy(entry);
            self.allocator.free(key);
            return err;
        };
        return entry;
    }

    /// Publish one sample to local readers. Returns false when no local topic
    /// exists, the payload does not fit, or the IPC queue is full; the caller
    /// then keeps the UDP/TCP path.
    pub fn publish(
        self: *Bus,
        writer: *LocalWriter,
        payload: []const u8,
        sn: types.SequenceNumber,
        timestamp: types.Timestamp,
        inline_qos: []const u8,
    ) bool {
        self.lock();
        const entry = self.entries.get(writer.topic_name);
        if (entry) |value| {
            if (value.degraded or !std.mem.eql(u8, value.type_name, writer.type_name)) {
                self.mutex.unlock();
                return false;
            }
        }
        self.mutex.unlock();
        const target = entry orelse return false;

        var publisher = target.topic.publisher();
        var loan = publisher.loan() catch return false;
        const total = header_len + inline_qos.len + payload.len;
        if (total > loan.capacity()) {
            publisher.cancel(&loan);
            return false;
        }
        writeHeader(loan.payload[0..header_len], writer.guid, sn, timestamp, inline_qos.len, payload.len);
        @memcpy(loan.payload[header_len .. header_len + inline_qos.len], inline_qos);
        @memcpy(loan.payload[header_len + inline_qos.len .. total], payload);
        loan.setLength(total) catch {
            publisher.cancel(&loan);
            return false;
        };
        _ = publisher.publish(&loan) catch {
            publisher.cancel(&loan);
            return false;
        };
        self.published += 1;
        return true;
    }

    /// Drain local IPC topics into their readers. Called from `Participant.step`.
    pub fn poll(self: *Bus) void {
        self.lock();
        defer self.mutex.unlock();
        var iterator = self.entries.valueIterator();
        while (iterator.next()) |entry_ptr| {
            const entry = entry_ptr.*;
            for (entry.reader_slots.items) |*slot| {
                var drained: usize = 0;
                while (drained < 256) : (drained += 1) {
                    var sample = (slot.subscriber.take() catch break) orelse break;
                    defer sample.release();
                    if (sample.payload.len < header_len) continue;
                    const header = readHeader(sample.payload[0..header_len]) orelse continue;
                    const inline_len: usize = header.inline_qos_len;
                    const payload_len: usize = header.payload_len;
                    if (header_len + inline_len + payload_len != sample.payload.len) continue;
                    const inline_qos = sample.payload[header_len .. header_len + inline_len];
                    const payload = sample.payload[header_len + inline_len ..];
                    const related = parseRelatedIdentity(inline_qos);
                    slot.reader.enqueueLocal(payload, header.sn, header.writer_guid, header.timestamp, related) catch continue;
                    self.received += 1;
                }
            }
        }
    }
};

const Header = struct {
    writer_guid: types.Guid,
    sn: types.SequenceNumber,
    timestamp: types.Timestamp,
    inline_qos_len: u32,
    payload_len: u32,
};

fn writeU16(buffer: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, @ptrCast(buffer[offset..].ptr), value, .little);
}
fn writeU32(buffer: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, @ptrCast(buffer[offset..].ptr), value, .little);
}
fn writeI32(buffer: []u8, offset: usize, value: i32) void {
    std.mem.writeInt(i32, @ptrCast(buffer[offset..].ptr), value, .little);
}
fn readU16(buffer: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, @ptrCast(buffer[offset..].ptr), .little);
}
fn readU32(buffer: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, @ptrCast(buffer[offset..].ptr), .little);
}
fn readI32(buffer: []const u8, offset: usize) i32 {
    return std.mem.readInt(i32, @ptrCast(buffer[offset..].ptr), .little);
}

fn writeHeader(
    buffer: []u8,
    writer_guid: types.Guid,
    sn: types.SequenceNumber,
    timestamp: types.Timestamp,
    inline_len: usize,
    payload_len: usize,
) void {
    writeU32(buffer, 0, magic);
    writeU16(buffer, 4, version);
    writeU16(buffer, 6, 0);
    const guid = writer_guid.toBytes();
    @memcpy(buffer[8..24], &guid);
    writeI32(buffer, 24, sn.high);
    writeU32(buffer, 28, sn.low);
    writeI32(buffer, 32, timestamp.seconds);
    writeU32(buffer, 36, timestamp.fraction);
    writeU32(buffer, 40, @intCast(inline_len));
    writeU32(buffer, 44, @intCast(payload_len));
    writeU32(buffer, 48, @intCast(std.os.linux.getpid()));
    writeU32(buffer, 52, 0);
}

fn readHeader(buffer: []const u8) ?Header {
    if (readU32(buffer, 0) != magic) return null;
    if (readU16(buffer, 4) != version) return null;
    var guid_bytes: [16]u8 = undefined;
    @memcpy(&guid_bytes, buffer[8..24]);
    return .{
        .writer_guid = types.Guid.fromBytes(guid_bytes),
        .sn = .{ .high = readI32(buffer, 24), .low = readU32(buffer, 28) },
        .timestamp = .{ .seconds = readI32(buffer, 32), .fraction = readU32(buffer, 36) },
        .inline_qos_len = readU32(buffer, 40),
        .payload_len = readU32(buffer, 44),
    };
}

fn parseRelatedIdentity(inline_qos: []const u8) ?types.SampleIdentity {
    if (inline_qos.len == 0) return null;
    const value = (parameter.find(inline_qos, .little, parameter.PID_RELATED_SAMPLE_IDENTITY) catch null) orelse
        (parameter.find(inline_qos, .little, parameter.PID_RELATED_SAMPLE_IDENTITY_CUSTOM) catch null) orelse
        return null;
    return types.SampleIdentity.decodeValue(value, .little);
}

fn durationNanos(duration: types.Duration) ?u64 {
    if (duration.isInfinite()) return null;
    const nanos = duration.toNanos();
    if (nanos <= 0) return null;
    return @intCast(nanos);
}

fn mapWriterQos(q: qos_mod.WriterQos) ipc.core.qos.Qos {
    return .{
        .reliability = if (q.reliability.kind == .reliable) .reliable else .best_effort,
        .durability = if (q.durability.kind == .transient_local) .transient_local else .@"volatile",
        .history = if (q.history.kind == .keep_all) .keep_all else .keep_last,
        .depth = @intCast(@max(q.history.depth, 1)),
        .deadline_ns = durationNanos(q.deadline),
        .lifespan_ns = durationNanos(q.lifespan),
        .liveliness_lease_ns = durationNanos(q.liveliness.lease_duration),
    };
}

fn mapReaderQos(q: qos_mod.ReaderQos) ipc.core.qos.Qos {
    return .{
        .reliability = if (q.reliability.kind == .reliable) .reliable else .best_effort,
        .durability = if (q.durability.kind == .transient_local) .transient_local else .@"volatile",
        .history = if (q.history.kind == .keep_all) .keep_all else .keep_last,
        .depth = @intCast(@max(q.history.depth, 1)),
        .deadline_ns = durationNanos(q.deadline),
        .liveliness_lease_ns = durationNanos(q.liveliness.lease_duration),
    };
}
