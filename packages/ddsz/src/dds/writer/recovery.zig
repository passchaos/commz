//! Bounded writer-driven retries for samples and fragments requested by readers.
const std = @import("std");
const types = @import("../../rtps/types.zig");
const transport = @import("../../transport/socket.zig");
const SpinLock = @import("../../sync.zig").SpinLock;

pub const max_requests = 128;
pub const max_retries = 3;
const minimum_delay = std.time.ns_per_ms;
const maximum_delay = std.time.ns_per_s;
const initial_delay = 5 * std.time.ns_per_ms;

/// ACK timing includes the peer's ACK delay. Karn's rule excludes samples
/// that could acknowledge more than one transmission of the same repair.
pub const Timing = struct {
    smoothed_ns: i64 = 0,
    variation_ns: i64 = 0,

    pub fn delay(self: Timing) i64 {
        if (self.smoothed_ns == 0) return initial_delay;
        return std.math.clamp(self.smoothed_ns + 4 * self.variation_ns, minimum_delay, maximum_delay);
    }

    pub fn observe(self: *Timing, elapsed_ns: i64) void {
        const sample = std.math.clamp(elapsed_ns, 1, maximum_delay);
        if (self.smoothed_ns == 0) {
            self.smoothed_ns = sample;
            self.variation_ns = @divTrunc(sample, 2);
            return;
        }
        const error_ns = @as(i64, @intCast(@abs(self.smoothed_ns - sample)));
        self.variation_ns = @divTrunc(3 * self.variation_ns + error_ns, 4);
        self.smoothed_ns = @divTrunc(7 * self.smoothed_ns + sample, 8);
    }
};

pub const Request = struct {
    kind: enum { fragment, sample } = .fragment,
    writer: types.Guid,
    reader: types.Guid,
    sn: types.SequenceNumber,
    fragments: types.FragmentNumberSet,
    source: transport.Address,
    sample_size: usize = 0,
    payload_protected: bool = false,
    /// Payload-protected repairs must resend one complete ciphertext instead
    /// of combining fragments encrypted with different IVs.
    full_sample_fragments: u32 = 0,
    first_sent_ns: i64 = 0,
    deadline_ns: i64 = 0,
    delay_ns: i64 = 0,
    cursor: u32 = 0,
    retries: u8 = 0,
    ambiguous_ack: bool = false,
};

pub const Retry = struct {
    request: Request,
    fragment_count: usize,
};

const Entry = struct {
    request: Request,
    ciphertext: ?[]u8 = null,
    retired: bool = false,
};

pub const Queue = struct {
    items: std.ArrayListUnmanaged(Entry) = .empty,
    next_ns: i64 = 0,
    lock: SpinLock = .{},
    allocator: ?std.mem.Allocator = null,
    cached_bytes: usize = 0,
    cache_limit: usize = 64 * 1024 * 1024,

    pub fn deinit(self: *Queue, gpa: std.mem.Allocator) void {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.items.items) |entry| self.releaseCipher(entry);
        self.items.deinit(gpa);
        self.items = .empty;
        self.next_ns = 0;
        self.allocator = null;
    }

    pub fn remember(self: *Queue, gpa: std.mem.Allocator, request: Request, now: i64, delay_ns: i64) !bool {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.allocator == null) self.allocator = gpa;
        var fresh = request;
        fresh.first_sent_ns = now;
        fresh.delay_ns = std.math.clamp(delay_ns, minimum_delay, maximum_delay);
        fresh.deadline_ns = now +| fresh.delay_ns;
        for (self.items.items) |*entry| {
            if (same(entry.request, request.writer, request.reader, request.sn)) {
                fresh.ambiguous_ack = true;
                if (!fresh.payload_protected) {
                    self.releaseCipher(entry.*);
                    entry.ciphertext = null;
                }
                entry.request = fresh;
                entry.retired = false;
                self.refresh();
                return true;
            }
        }
        if (self.items.items.len >= max_requests) return false;
        try self.items.append(gpa, .{ .request = fresh });
        self.refresh();
        return true;
    }

    /// The caller transfers ownership only on success. Allow one oversized
    /// ciphertext by itself, bounded by the participant's sample-size limit.
    pub fn putCipher(self: *Queue, writer: types.Guid, reader: types.Guid, sn: types.SequenceNumber, ciphertext: []u8) bool {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.items.items) |*entry| {
            if (!same(entry.request, writer, reader, sn)) continue;
            if (entry.ciphertext != null) return false;
            if (self.cached_bytes != 0 and
                (self.cached_bytes >= self.cache_limit or ciphertext.len > self.cache_limit - self.cached_bytes)) return false;
            entry.ciphertext = ciphertext;
            self.cached_bytes += ciphertext.len;
            return true;
        }
        return false;
    }

    /// A deep copy keeps a concurrent ACK or history prune from invalidating
    /// a protected retransmission. This lock can be used without the
    /// participant mutex, including a batch that holds the writer send lock.
    pub fn cloneCipher(self: *Queue, gpa: std.mem.Allocator, writer: types.Guid, reader: types.Guid, sn: types.SequenceNumber) !?[]u8 {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.items.items) |entry| {
            if (!same(entry.request, writer, reader, sn)) continue;
            if (entry.ciphertext) |bytes| return try gpa.dupe(u8, bytes);
            return null;
        }
        return null;
    }

    pub const CipherResult = union(enum) { stored, replacement: []u8, unavailable };

    /// Preserve the caller's buffer while installing an immutable queue copy.
    /// If another sender installed first, return its ciphertext for this send.
    pub fn reuseOrCacheCipher(self: *Queue, gpa: std.mem.Allocator, writer: types.Guid, reader: types.Guid, sn: types.SequenceNumber, proposed: []const u8) !CipherResult {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.items.items) |*entry| {
            if (!same(entry.request, writer, reader, sn)) continue;
            if (entry.ciphertext) |bytes| return .{ .replacement = try gpa.dupe(u8, bytes) };
            if (self.cached_bytes != 0 and
                (self.cached_bytes >= self.cache_limit or proposed.len > self.cache_limit - self.cached_bytes)) return .unavailable;
            entry.ciphertext = try self.allocator.?.dupe(u8, proposed);
            self.cached_bytes += proposed.len;
            return .stored;
        }
        return .unavailable;
    }

    pub fn hasCipher(self: *Queue, writer: types.Guid, reader: types.Guid, sn: types.SequenceNumber) bool {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.items.items) |entry| {
            if (same(entry.request, writer, reader, sn)) return entry.ciphertext != null;
        }
        return false;
    }

    pub fn acknowledge(self: *Queue, writer: types.Guid, reader: types.Guid, through: i64, now: i64) ?i64 {
        self.lock.lock();
        defer self.lock.unlock();
        var sample: ?i64 = null;
        var i: usize = 0;
        while (i < self.items.items.len) {
            const request = self.items.items[i].request;
            if (!request.writer.eql(writer) or !request.reader.eql(reader) or request.sn.toI64() > through) {
                i += 1;
                continue;
            }
            const elapsed = now - request.first_sent_ns;
            if (!request.ambiguous_ack and elapsed > 0) sample = if (sample) |previous| @min(previous, elapsed) else elapsed;
            self.removeAt(i);
        }
        self.refresh();
        return sample;
    }

    /// Stop auxiliary sample retries for covered zero bits. The reader no
    /// longer requests these samples; cumulative history ACK state is kept
    /// separately and only advances through the bitmap base.
    pub fn discardUnrequestedSamples(self: *Queue, writer: types.Guid, reader: types.Guid, set: *const types.SequenceNumberSet) void {
        self.lock.lock();
        defer self.lock.unlock();
        const base = set.base.toI64();
        var i: usize = 0;
        while (i < self.items.items.len) {
            const request = self.items.items[i].request;
            const offset = request.sn.toI64() - base;
            if (request.kind == .sample and request.writer.eql(writer) and request.reader.eql(reader) and
                offset >= 0 and offset < set.num_bits and !set.contains(request.sn))
            {
                self.removeAt(i);
            } else i += 1;
        }
        self.refresh();
    }

    pub fn cancel(self: *Queue, writer: types.Guid, reader: types.Guid, sn: types.SequenceNumber) void {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.items.items, 0..) |entry, i| {
            if (same(entry.request, writer, reader, sn)) {
                self.removeAt(i);
                self.refresh();
                return;
            }
        }
    }

    pub fn cancelReader(self: *Queue, writer: types.Guid, reader: types.Guid) void {
        self.lock.lock();
        defer self.lock.unlock();
        var i: usize = 0;
        while (i < self.items.items.len) {
            const request = self.items.items[i].request;
            if (request.writer.eql(writer) and request.reader.eql(reader)) self.removeAt(i) else i += 1;
        }
        self.refresh();
    }

    pub fn cancelWriter(self: *Queue, writer: types.Guid) void {
        self.lock.lock();
        defer self.lock.unlock();
        var i: usize = 0;
        while (i < self.items.items.len) {
            if (self.items.items[i].request.writer.eql(writer)) self.removeAt(i) else i += 1;
        }
        self.refresh();
    }

    /// Split a large bitmap across bounded passes. Keep the last pass's
    /// ciphertext alive until its send completes, then retire the request.
    pub fn takeDue(self: *Queue, now: i64, fragment_limit: usize) ?Retry {
        self.lock.lock();
        defer self.lock.unlock();
        if (fragment_limit == 0 or self.next_ns == 0 or self.next_ns > now) return null;
        var selected: ?usize = null;
        for (self.items.items, 0..) |entry, i| {
            if (entry.retired or entry.request.deadline_ns > now) continue;
            if (selected == null or entry.request.deadline_ns < self.items.items[selected.?].request.deadline_ns) selected = i;
        }
        return self.takeAt(selected orelse return null, now, fragment_limit);
    }

    pub fn takeSampleDue(self: *Queue, writer: types.Guid, reader: types.Guid, now: i64, bytes_left: usize) ?Retry {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.items.items, 0..) |entry, i| {
            const request = entry.request;
            if (entry.retired or request.kind != .sample or request.deadline_ns > now) continue;
            if (!request.writer.eql(writer) or !request.reader.eql(reader) or request.sample_size + 64 > bytes_left) continue;
            return self.takeAt(i, now, 1);
        }
        return null;
    }

    fn takeAt(self: *Queue, index: usize, now: i64, fragment_limit: usize) Retry {
        const entry = &self.items.items[index];
        const pending = &entry.request;
        var retry = pending.*;
        var count: usize = 0;
        if (pending.kind == .sample or pending.full_sample_fragments > 0) {
            count = @max(1, pending.full_sample_fragments);
            pending.cursor = pending.fragments.num_bits;
        } else {
            retry.fragments = .{ .base = pending.fragments.base };
            while (pending.cursor < pending.fragments.num_bits and count < fragment_limit) {
                const fragment = pending.fragments.base + pending.cursor;
                pending.cursor += 1;
                if (!pending.fragments.contains(fragment)) continue;
                retry.fragments.add(fragment);
                count += 1;
            }
        }
        pending.ambiguous_ack = true;
        if (pending.cursor >= pending.fragments.num_bits) {
            pending.retries += 1;
            pending.cursor = 0;
            pending.delay_ns = @min(maximum_delay, pending.delay_ns * 2);
            pending.deadline_ns = now +| pending.delay_ns;
            entry.retired = pending.retries == max_retries;
        } else pending.deadline_ns = now;
        self.refresh();
        return .{ .request = retry, .fragment_count = count };
    }

    pub fn finish(self: *Queue, writer: types.Guid, reader: types.Guid, sn: types.SequenceNumber) void {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.items.items, 0..) |entry, i| {
            if (entry.retired and same(entry.request, writer, reader, sn)) {
                self.removeAt(i);
                self.refresh();
                return;
            }
        }
    }

    fn same(request: Request, writer: types.Guid, reader: types.Guid, sn: types.SequenceNumber) bool {
        return request.writer.eql(writer) and request.reader.eql(reader) and request.sn.eql(sn);
    }

    fn releaseCipher(self: *Queue, entry: Entry) void {
        if (entry.ciphertext) |bytes| {
            self.cached_bytes -= bytes.len;
            self.allocator.?.free(bytes);
        }
    }

    fn removeAt(self: *Queue, index: usize) void {
        self.releaseCipher(self.items.items[index]);
        _ = self.items.swapRemove(index);
    }

    fn refresh(self: *Queue) void {
        self.next_ns = 0;
        for (self.items.items) |entry| {
            if (entry.retired) continue;
            const due = entry.request.deadline_ns;
            if (self.next_ns == 0 or due < self.next_ns) self.next_ns = due;
        }
    }
};

/// No queued pointers or borrowed history survive the participant mutex.
/// An oversized protected sample consumes one pass on its own.
pub fn pump(participant: anytype, now: i64, comptime repair: anytype) void {
    const due = participant.repair_due_ns.load(.acquire);
    if (due == 0 or due > now) return;
    var bytes_left: usize = 256 * 1024;
    var groups_left: usize = 16;
    while (bytes_left > 0 and groups_left > 0) : (groups_left -= 1) {
        var group: [max_requests]Request = undefined;
        var count: usize = 0;
        participant.mutex.lock();
        const next = participant.repair_queue.takeDue(now, @max(1, bytes_left / @max(@as(usize, 1), participant.config.fragment_size)));
        if (next) |retry| {
            const request = retry.request;
            group[0] = request;
            count = 1;
            const cost = if (request.kind == .sample) request.sample_size + 64 else retry.fragment_count * @as(usize, participant.config.fragment_size);
            bytes_left -|= cost;
            if (request.kind == .sample) {
                while (count < group.len) {
                    const extra = participant.repair_queue.takeSampleDue(request.writer, request.reader, now, bytes_left) orelse break;
                    group[count] = extra.request;
                    count += 1;
                    bytes_left -|= extra.request.sample_size + 64;
                }
            }
        }
        participant.repair_due_ns.store(participant.repair_queue.next_ns, .release);
        participant.mutex.unlock();
        if (count == 0) break;
        repair(participant, group[0..count], (group[0].retries & 1) == 0);
        participant.mutex.lock();
        for (group[0..count]) |request| participant.repair_queue.finish(request.writer, request.reader, request.sn);
        participant.repair_due_ns.store(participant.repair_queue.next_ns, .release);
        participant.mutex.unlock();
    }
}

fn testRequest(sn: i64) Request {
    var fragments: types.FragmentNumberSet = .{ .base = 1 };
    fragments.add(1);
    return .{
        .writer = types.Guid.init(.{ .bytes = [_]u8{1} ** 12 }, types.EntityId.fromU32(0x103)),
        .reader = types.Guid.init(.{ .bytes = [_]u8{2} ** 12 }, types.EntityId.fromU32(0x204)),
        .sn = types.SequenceNumber.fromI64(sn),
        .fragments = fragments,
        .source = transport.Address.v4(.{ 127, 0, 0, 1 }, 12345),
    };
}

test "fragment recovery ACKs retire only their reader and writer and exclude ambiguous RTT" {
    var queue: Queue = .{};
    defer queue.deinit(std.testing.allocator);
    const first = testRequest(1);
    var other = testRequest(2);
    other.reader.entity = types.EntityId.fromU32(0x304);
    try std.testing.expect(try queue.remember(std.testing.allocator, first, 0, initial_delay));
    try std.testing.expect(try queue.remember(std.testing.allocator, other, 0, initial_delay));
    try std.testing.expectEqual(@as(?i64, 200_000), queue.acknowledge(first.writer, first.reader, 1, 200_000));
    try std.testing.expectEqual(@as(usize, 1), queue.items.items.len);
    try std.testing.expect(try queue.remember(std.testing.allocator, other, 300_000, initial_delay));
    try std.testing.expect(queue.acknowledge(other.writer, other.reader, 2, 400_000) == null);
    try std.testing.expectEqual(@as(i64, 0), queue.next_ns);
}

test "fragment recovery bitmap chunks retain holes and stop after bounded backoff" {
    var queue: Queue = .{};
    defer queue.deinit(std.testing.allocator);
    var request = testRequest(1);
    request.fragments = .{ .base = 1 };
    for ([_]u32{ 1, 3, 5, 7 }) |fragment| request.fragments.add(fragment);
    try std.testing.expect(try queue.remember(std.testing.allocator, request, 0, initial_delay));
    try std.testing.expect(queue.takeDue(initial_delay - 1, 2) == null);
    const head = queue.takeDue(initial_delay, 2).?;
    try std.testing.expect(head.request.fragments.contains(1) and head.request.fragments.contains(3));
    try std.testing.expect(!head.request.fragments.contains(5));
    const tail = queue.takeDue(initial_delay, 2).?;
    try std.testing.expect(tail.request.fragments.contains(5) and tail.request.fragments.contains(7));
    try std.testing.expectEqual(3 * initial_delay, queue.next_ns);
    _ = queue.takeDue(queue.next_ns, 4).?;
    try std.testing.expectEqual(7 * initial_delay, queue.next_ns);
    _ = queue.takeDue(queue.next_ns, 4).?;
    try std.testing.expectEqual(@as(i64, 0), queue.next_ns);
}

test "fragment recovery protected requests stay whole and ACK after retries has no RTT sample" {
    var queue: Queue = .{};
    defer queue.deinit(std.testing.allocator);
    var request = testRequest(1);
    request.full_sample_fragments = 100;
    try std.testing.expect(try queue.remember(std.testing.allocator, request, 0, initial_delay));
    const retry = queue.takeDue(initial_delay, 2).?;
    try std.testing.expectEqual(@as(usize, 100), retry.fragment_count);
    try std.testing.expect(queue.acknowledge(request.writer, request.reader, 1, initial_delay + 1) == null);
    try std.testing.expectEqual(@as(i64, 0), queue.next_ns);
}

test "fragment recovery queue capacity and endpoint cleanup are bounded" {
    var queue: Queue = .{};
    defer queue.deinit(std.testing.allocator);
    for (0..max_requests) |i| try std.testing.expect(try queue.remember(std.testing.allocator, testRequest(@intCast(i + 1)), 0, initial_delay));
    try std.testing.expect(!try queue.remember(std.testing.allocator, testRequest(max_requests + 1), 0, initial_delay));
    const request = testRequest(1);
    queue.cancelReader(request.writer, request.reader);
    try std.testing.expectEqual(@as(i64, 0), queue.next_ns);
    try std.testing.expect(try queue.remember(std.testing.allocator, request, 0, initial_delay));
    queue.cancelWriter(request.writer);
    try std.testing.expectEqual(@as(usize, 0), queue.items.items.len);
}

test "fragment recovery RTT filter follows ACK timing and clamps retransmit delay" {
    var timing: Timing = .{};
    try std.testing.expectEqual(initial_delay, timing.delay());
    timing.observe(std.time.ns_per_ms);
    try std.testing.expectEqual(@as(i64, 3 * std.time.ns_per_ms), timing.delay());
    timing.observe(std.time.ns_per_ms);
    try std.testing.expectEqual(@as(i64, 2_500_000), timing.delay());
    for (0..50) |_| timing.observe(1);
    try std.testing.expectEqual(@as(i64, minimum_delay), timing.delay());
    for (0..50) |_| timing.observe(maximum_delay);
    try std.testing.expect(timing.delay() <= maximum_delay);
}

test "fragment recovery ciphertext survives final retry and a refreshed reader request" {
    var queue: Queue = .{};
    defer queue.deinit(std.testing.allocator);
    var request = testRequest(1);
    request.full_sample_fragments = 3;
    request.payload_protected = true;
    try std.testing.expect(try queue.remember(std.testing.allocator, request, 0, initial_delay));
    const bytes = try std.testing.allocator.dupe(u8, "immutable ciphertext");
    try std.testing.expect(queue.putCipher(request.writer, request.reader, request.sn, bytes));
    for (0..max_retries) |_| _ = queue.takeDue(queue.next_ns, 3).?;
    try std.testing.expectEqual(@as(i64, 0), queue.next_ns);
    const copy = (try queue.cloneCipher(std.testing.allocator, request.writer, request.reader, request.sn)).?;
    defer std.testing.allocator.free(copy);
    try std.testing.expectEqualSlices(u8, "immutable ciphertext", copy);
    try std.testing.expect(try queue.remember(std.testing.allocator, request, std.time.ns_per_s, initial_delay));
    queue.finish(request.writer, request.reader, request.sn);
    try std.testing.expectEqual(@as(usize, 1), queue.items.items.len);
    _ = queue.acknowledge(request.writer, request.reader, 1, 2 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 0), queue.cached_bytes);
    try std.testing.expectEqualSlices(u8, "immutable ciphertext", copy);
}

test "fragment recovery ciphertext memory bound allows one oversized sample and frees ACKed storage" {
    var queue: Queue = .{ .cache_limit = 32 };
    defer queue.deinit(std.testing.allocator);
    var first = testRequest(1);
    first.full_sample_fragments = 3;
    first.payload_protected = true;
    var second = testRequest(2);
    second.full_sample_fragments = 3;
    second.payload_protected = true;
    try std.testing.expect(try queue.remember(std.testing.allocator, first, 0, initial_delay));
    try std.testing.expect(try queue.remember(std.testing.allocator, second, 0, initial_delay));
    const oversized = try std.testing.allocator.alloc(u8, 33);
    try std.testing.expect(queue.putCipher(first.writer, first.reader, first.sn, oversized));
    const rejected = try std.testing.allocator.alloc(u8, 16);
    try std.testing.expect(!queue.putCipher(second.writer, second.reader, second.sn, rejected));
    std.testing.allocator.free(rejected);
    _ = queue.acknowledge(first.writer, first.reader, 1, initial_delay);
    const accepted = try std.testing.allocator.alloc(u8, 16);
    try std.testing.expect(queue.putCipher(second.writer, second.reader, second.sn, accepted));
    queue.cancelReader(second.writer, second.reader);
    try std.testing.expectEqual(@as(usize, 0), queue.cached_bytes);
}

test "sample recovery batches only due samples for the same reader within its byte budget" {
    var queue: Queue = .{};
    defer queue.deinit(std.testing.allocator);
    var first = testRequest(1);
    first.kind = .sample;
    first.sample_size = 280;
    first.full_sample_fragments = 1;
    var second = first;
    second.sn = types.SequenceNumber.fromI64(2);
    var other = first;
    other.sn = types.SequenceNumber.fromI64(3);
    other.reader.entity = types.EntityId.fromU32(0x304);
    try std.testing.expect(try queue.remember(std.testing.allocator, first, 0, initial_delay));
    try std.testing.expect(try queue.remember(std.testing.allocator, second, 0, initial_delay));
    try std.testing.expect(try queue.remember(std.testing.allocator, other, 0, initial_delay));
    _ = queue.takeDue(initial_delay, 1).?;
    try std.testing.expect(queue.takeSampleDue(first.writer, first.reader, initial_delay, 343) == null);
    const next = queue.takeSampleDue(first.writer, first.reader, initial_delay, 344).?;
    try std.testing.expectEqual(@as(i64, 2), next.request.sn.toI64());
    try std.testing.expect(queue.takeSampleDue(first.writer, first.reader, initial_delay, 4096) == null);
    try std.testing.expect(queue.takeDue(initial_delay, 1).?.request.reader.eql(other.reader));
}

test "sample recovery ciphertext proposals keep the first cached encoding" {
    var queue: Queue = .{};
    defer queue.deinit(std.testing.allocator);
    var request = testRequest(1);
    request.kind = .sample;
    request.payload_protected = true;
    request.full_sample_fragments = 1;
    try std.testing.expect(try queue.remember(std.testing.allocator, request, 0, initial_delay));
    try std.testing.expect((try queue.reuseOrCacheCipher(std.testing.allocator, request.writer, request.reader, request.sn, "first ciphertext")) == .stored);
    const result = try queue.reuseOrCacheCipher(std.testing.allocator, request.writer, request.reader, request.sn, "different ciphertext");
    const existing = result.replacement;
    defer std.testing.allocator.free(existing);
    try std.testing.expectEqualSlices(u8, "first ciphertext", existing);
    _ = queue.acknowledge(request.writer, request.reader, 1, initial_delay);
    try std.testing.expectEqual(@as(usize, 0), queue.cached_bytes);
}

test "sample recovery zero bitmap bits stop only covered sample retries" {
    var queue: Queue = .{};
    defer queue.deinit(std.testing.allocator);
    var request = testRequest(1);
    request.kind = .sample;
    request.full_sample_fragments = 1;
    for (1..6) |sn| {
        request.sn = types.SequenceNumber.fromI64(@intCast(sn));
        try std.testing.expect(try queue.remember(std.testing.allocator, request, 0, initial_delay));
    }
    var other = request;
    other.reader.entity = types.EntityId.fromU32(0x304);
    other.sn = types.SequenceNumber.fromI64(3);
    try std.testing.expect(try queue.remember(std.testing.allocator, other, 0, initial_delay));
    var fragment = request;
    fragment.kind = .fragment;
    fragment.sn = types.SequenceNumber.fromI64(4);
    try std.testing.expect(try queue.remember(std.testing.allocator, fragment, 0, initial_delay));
    var set = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(2));
    set.add(types.SequenceNumber.fromI64(2));
    set.num_bits = 3;
    queue.discardUnrequestedSamples(request.writer, request.reader, &set);
    // SN 1 is below the base, SN 5 is outside the bitmap, SN 4 is a
    // fragment request, and the other reader's SN 3 is unrelated.
    try std.testing.expectEqual(@as(usize, 5), queue.items.items.len);
    _ = queue.acknowledge(request.writer, request.reader, 1, initial_delay);
    try std.testing.expectEqual(@as(usize, 4), queue.items.items.len);
}
