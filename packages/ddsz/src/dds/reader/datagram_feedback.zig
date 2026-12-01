//! Coalesce receive feedback until the complete RTPS message is processed.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const wire = @import("../../rtps/wire.zig");
const transport = @import("../../transport/socket.zig");
const security = @import("../security_endpoint.zig");

pub const Request = struct {
    writer: types.Guid,
    reader: types.EntityId,
    destination: transport.Address,
    key: ?security.KeyMaterial,
    rtps_protect: bool,
};

threadlocal var current: ?*Batch = null;

/// Preserve single-DATA latency/piggyback behavior. Hidden encrypted
/// submessages are conservatively scoped and share their outer receive batch.
pub fn required(packet: []const u8) bool {
    var message = wire.Message.parse(packet) catch return false;
    var count: usize = 0;
    while (message.next() catch return true) |sub| {
        const offset: usize = switch (sub.kind) {
            .sec_prefix, .srtps_prefix => return true,
            .data, .data_frag => 8,
            .heartbeat, .heartbeat_frag, .gap => 4,
            else => continue,
        };
        if (sub.body.len < offset + 4) continue;
        const writer = types.EntityId.fromU32(std.mem.readInt(u32, sub.body[offset..][0..4], .big));
        if (writer.isBuiltin()) continue;
        count += 1;
        if (count > 1) return true;
    }
    return false;
}

pub const Batch = struct {
    owner: ?*anyopaque = null,
    previous: ?*Batch = null,
    requests: [16]Request = undefined,
    count: usize = 0,

    pub fn begin(self: *Batch, owner: *anyopaque) bool {
        if (active(owner)) return false;
        self.owner = owner;
        self.previous = current;
        // A batch is single-use. Resetting here lets the receive path keep
        // the 2.7 KiB request array undefined instead of zeroing it for every
        // datagram, including the single-DATA fast path that never queues.
        self.count = 0;
        current = self;
        return true;
    }

    pub fn end(self: *Batch) void {
        std.debug.assert(current == self);
        current = self.previous;
    }
};

pub fn active(owner: *anyopaque) bool {
    return if (current) |batch| batch.owner == owner else false;
}

/// Returns false outside a receive message or when the bounded array is
/// full. The caller then sends normally, so feedback is never dropped.
pub fn queue(owner: *anyopaque, request: Request) bool {
    const batch = current orelse return false;
    if (batch.owner != owner) return false;
    for (batch.requests[0..batch.count]) |*pending| {
        if (!pending.writer.eql(request.writer) or !pending.reader.eql(request.reader)) continue;
        const protect = pending.rtps_protect or request.rtps_protect;
        const key = if (request.key != null) request.key else pending.key;
        pending.* = request;
        pending.rtps_protect = protect;
        pending.key = key;
        return true;
    }
    if (batch.count == batch.requests.len) return false;
    batch.requests[batch.count] = request;
    batch.count += 1;
    return true;
}

pub fn send(participant: anytype, request: Request, comptime Ops: type) void {
    participant.mutex.lock();
    const endpoint = participant.remote_endpoints.getPtr(request.writer) orelse {
        participant.mutex.unlock();
        return;
    };
    if (endpoint.kind != .writer or endpoint.reliability != .reliable) {
        participant.mutex.unlock();
        return;
    }
    var selected: ?*Ops.Reader = null;
    for (participant.readers.items) |reader| {
        if (!reader.guid.entity.eql(request.reader) or !reader.isEnabled() or !reader.qos.isReliable()) continue;
        for (reader.matched.items) |matched| {
            if (matched.guid.eql(request.writer)) {
                selected = reader;
                break;
            }
        }
        break;
    }
    const reader = selected orelse {
        participant.mutex.unlock();
        return;
    };
    const rx = endpoint.rx orelse {
        participant.mutex.unlock();
        return;
    };
    var set = rx.missingSet();
    if (set.num_bits == 0 and reader.qos.disable_positive_acks) {
        participant.mutex.unlock();
        return;
    }
    const count = rx.nextCount();
    var key = request.key;
    if (key != null or (endpoint.has_security_info and endpoint.security_info.hasProtection())) {
        const state = reader.security orelse {
            participant.mutex.unlock();
            return;
        };
        key = state.material;
    }
    endpoint.last_ack_ns = types.monotonicNanos();
    endpoint.last_nack_base = if (set.num_bits == 0) 0 else set.base.toI64();
    endpoint.pending_ack_ns = 0;
    if (endpoint.ack_deferred) _ = participant.deferred_acks.fetchSub(1, .monotonic);
    endpoint.ack_deferred = false;
    participant.mutex.unlock();
    const dest = Ops.destination(participant, request.writer, request.destination);
    Ops.ack(participant, Ops.socket(participant, dest).*, dest, request.writer.prefix, request.reader, request.writer.entity, &set, count, set.num_bits == 0, key, request.rtps_protect) catch {};
}

fn testRequest(index: u24) Request {
    return .{
        .writer = types.Guid.init(.{ .bytes = [_]u8{0x72} ** 12 }, types.EntityId.userWriter(index, false)),
        .reader = types.EntityId.userReader(1, false),
        .destination = transport.Address.v4(.{ 127, 0, 0, 1 }, 1),
        .key = null,
        .rtps_protect = false,
    };
}

test "datagram feedback single DATA keeps its original fast path" {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    var builder = try wire.Builder.init(std.testing.allocator, &bytes, .{}, .little);
    try builder.addData(.unknown, types.EntityId.userWriter(1, false), types.SequenceNumber.fromI64(1), null, &.{0}, false);
    try std.testing.expect(!required(bytes.items));
    try builder.addData(.unknown, types.EntityId.userWriter(1, false), types.SequenceNumber.fromI64(2), null, &.{0}, false);
    try std.testing.expect(required(bytes.items));
}

test "datagram feedback coalesces one writer-reader pair and releases receive scope" {
    var owner: u8 = 0;
    var batch: Batch = .{};
    try std.testing.expect(batch.begin(&owner));
    try std.testing.expect(queue(&owner, testRequest(1)));
    var newer = testRequest(1);
    newer.destination.port = 2;
    try std.testing.expect(queue(&owner, newer));
    try std.testing.expectEqual(@as(usize, 1), batch.count);
    try std.testing.expectEqual(@as(u16, 2), batch.requests[0].destination.port);
    batch.end();
    try std.testing.expect(!queue(&owner, testRequest(1)));
}

test "datagram feedback begin resets a reused batch" {
    var owner: u8 = 0;
    var batch: Batch = undefined;
    try std.testing.expect(batch.begin(&owner));
    try std.testing.expect(queue(&owner, testRequest(1)));
    try std.testing.expectEqual(@as(usize, 1), batch.count);
    batch.end();
    try std.testing.expect(batch.begin(&owner));
    try std.testing.expectEqual(@as(usize, 0), batch.count);
    batch.end();
}

test "datagram feedback nested owners and decrypted redispatch retain the outer scope" {
    var owner_a: u8 = 0;
    var owner_b: u8 = 0;
    var outer: Batch = .{};
    var inner: Batch = .{};
    var decrypted: Batch = .{};
    try std.testing.expect(outer.begin(&owner_a));
    try std.testing.expect(!decrypted.begin(&owner_a));
    try std.testing.expect(inner.begin(&owner_b));
    try std.testing.expect(queue(&owner_b, testRequest(2)));
    inner.end();
    try std.testing.expect(queue(&owner_a, testRequest(1)));
    outer.end();
    try std.testing.expectEqual(@as(usize, 1), outer.count);
    try std.testing.expectEqual(@as(usize, 1), inner.count);
}

test "datagram feedback later requests retain protection and key rotation" {
    var owner: u8 = 0;
    var batch: Batch = .{};
    try std.testing.expect(batch.begin(&owner));
    defer batch.end();
    var prng = std.Random.DefaultPrng.init(0x73);
    var protected = testRequest(1);
    protected.key = security.KeyMaterial.generate(prng.random(), 45);
    protected.rtps_protect = true;
    try std.testing.expect(queue(&owner, protected));
    try std.testing.expect(queue(&owner, testRequest(1)));
    try std.testing.expectEqualDeep(protected.key, batch.requests[0].key);
    try std.testing.expect(batch.requests[0].rtps_protect);
    protected.key = security.KeyMaterial.generate(prng.random(), 46);
    try std.testing.expect(queue(&owner, protected));
    try std.testing.expectEqualDeep(protected.key, batch.requests[0].key);
}

test "datagram feedback array overflow falls back to immediate sending" {
    var owner: u8 = 0;
    var batch: Batch = .{};
    try std.testing.expect(batch.begin(&owner));
    defer batch.end();
    for (0..16) |i| try std.testing.expect(queue(&owner, testRequest(@intCast(i))));
    try std.testing.expect(!queue(&owner, testRequest(16)));
    try std.testing.expectEqual(@as(usize, 16), batch.count);
}

test "datagram feedback receive scopes are isolated across threads" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var owner: u8 = 0;
    var batch: Batch = .{};
    try std.testing.expect(batch.begin(&owner));
    defer batch.end();
    const Probe = struct {
        fn run(pointer: *u8, result: *bool) void {
            result.* = queue(pointer, testRequest(1));
        }
    };
    var queued = true;
    const thread = try std.Thread.spawn(.{}, Probe.run, .{ &owner, &queued });
    thread.join();
    try std.testing.expect(!queued);
    try std.testing.expectEqual(@as(usize, 0), batch.count);
}
