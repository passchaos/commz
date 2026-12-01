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
    /// Payload budget used when the writer does not advertise a type size.
    default_max_payload: u32,
    /// Upper bound for one topic's data area (block_size * block_count).
    block_budget: u64,
    /// Samples published into local IPC topics.
    published: u64 = 0,
    /// Samples delivered to local readers through IPC.
    received: u64 = 0,

    pub fn create(
        allocator: std.mem.Allocator,
        domain_id: u32,
        registry_dir: ?[]const u8,
        default_max_payload: u32,
        block_budget: u64,
    ) !*Bus {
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
            .default_max_payload = default_max_payload,
            .block_budget = block_budget,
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
        const entry = self.ensureEntry(reader.topic_name, reader.type_name, mapReaderQos(reader.qos), reader.type_max_size) catch return;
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

        // Prefer the writer's advertised type size. Dynamic/raw writers leave
        // it at zero, so fall back to the participant's payload budget.
        const payload_hint: u64 = if (max_payload != 0) max_payload else self.default_max_payload;
        const block_size: u64 = @max(@as(u64, 4096), payload_hint + header_len + 256);
        // The IPC ring is a transport buffer, not the DDS history; a deep QoS
        // depth must not turn into a huge mapping.
        const depth: u64 = @min(@max(@as(u64, qos.depth), 8), 1024);
        // Keep one topic's data area bounded: a deep reliable history must not
        // turn into a multi-gigabyte mapping when blocks are large.
        const max_blocks: u64 = @max(@as(u64, 8), self.block_budget / block_size);
        const block_count: u64 = @min(@max(depth * 2, 8), max_blocks);
        // The ring requires a power-of-two capacity; the block pool does not.
        const ring_capacity: u64 = @max(@as(u64, 2), std.math.floorPowerOfTwo(u64, block_count));
        const opened = self.registry.createOrOpen(ipc_name, .{
            .name = ipc_name,
            .block_size = block_size,
            .block_count = block_count,
            .ring_capacity = ring_capacity,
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

    fn entryFor(self: *Bus, writer: *LocalWriter) ?*Entry {
        self.lock();
        const entry = self.entries.get(writer.topic_name);
        if (entry) |value| {
            if (value.degraded or !std.mem.eql(u8, value.type_name, writer.type_name)) {
                self.mutex.unlock();
                return null;
            }
        }
        self.mutex.unlock();
        return entry;
    }

    fn publishEntry(
        self: *Bus,
        target: *Entry,
        writer: *LocalWriter,
        payload: []const u8,
        sn: types.SequenceNumber,
        timestamp: types.Timestamp,
        inline_qos: []const u8,
    ) bool {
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
        const target = self.entryFor(writer) orelse return false;
        return self.publishEntry(target, writer, payload, sn, timestamp, inline_qos);
    }

    /// Publish a contiguous sequence number range. Returns the number of
    /// samples accepted; the caller only skips the UDP path for local readers
    /// when every sample made it into shared memory. A preflight against the
    /// free-block counter keeps partial batches rare, and any gap is repaired
    /// by the regular reliable ACKNACK path.
    pub fn publishBatch(
        self: *Bus,
        writer: *LocalWriter,
        payloads: []const []const u8,
        first_sn: types.SequenceNumber,
        timestamp: types.Timestamp,
        inline_qos: []const u8,
    ) usize {
        if (payloads.len == 0) return 0;
        const target = self.entryFor(writer) orelse return 0;
        if (target.topic.header.free_count.load(.acquire) < payloads.len) return 0;
        var published: usize = 0;
        for (payloads, 0..) |payload, index| {
            const sn = types.SequenceNumber.fromI64(first_sn.toI64() + @as(i64, @intCast(index)));
            if (!self.publishEntry(target, writer, payload, sn, timestamp, inline_qos)) break;
            published += 1;
        }
        return published;
    }

    /// Drain local IPC topics into their readers. Called from `Participant.step`.
    pub fn poll(self: *Bus) void {
        const Ack = struct { reader: *LocalReader, writer_guid: types.Guid };
        var acks: [32]Ack = undefined;
        var ack_count: usize = 0;

        self.lock();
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
                    // Reliable writers still need an ACKNACK so their history
                    // can be released and `waitForHistorySpace` can unblock.
                    // One cumulative ACK per writer per poll is enough.
                    if (slot.reader.qos.isReliable()) {
                        var known = false;
                        for (acks[0..ack_count]) |ack| {
                            if (ack.reader == slot.reader and ack.writer_guid.eql(header.writer_guid)) {
                                known = true;
                                break;
                            }
                        }
                        if (!known and ack_count < acks.len) {
                            acks[ack_count] = .{ .reader = slot.reader, .writer_guid = header.writer_guid };
                            ack_count += 1;
                        }
                    }
                }
            }
        }
        self.mutex.unlock();

        for (acks[0..ack_count]) |ack| {
            ack.reader.participant.ackLocalDelivery(ack.reader, ack.writer_guid);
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
