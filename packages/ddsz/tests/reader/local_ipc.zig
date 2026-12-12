//! DDS acceptance regressions at the shared-memory ingress boundary.
const std = @import("std");
const ddsz = @import("ddsz");
const types = ddsz.rtps.types;
const qos = ddsz.dds.qos;
const gpa = std.testing.allocator;

const Pair = struct {
    writer_participant: ddsz.Participant,
    reader_participant: ddsz.Participant,
    dir: []u8,
    reader_dir: ?[]u8 = null,

    fn init(domain: u32, lean: bool, threshold: u32) !Pair {
        return initSettings(domain, lean, threshold, true, true, false);
    }

    fn initSettings(domain: u32, lean: bool, threshold: u32, writer_ipc: bool, reader_ipc: bool, separate_registry: bool) !Pair {
        const dir = try std.fmt.allocPrint(gpa, "/tmp/ddsz-accept-{d}-{d}", .{ std.os.linux.getpid(), domain });
        errdefer gpa.free(dir);
        var config = ddsz.ParticipantConfig{
            .domain_id = domain,
            .local_ipc = writer_ipc,
            .local_ipc_lean = lean,
            .local_ipc_zero_copy_threshold = threshold,
            .local_ipc_registry_dir = dir,
            .announce_interval_ms = 100,
            .lease_duration_ms = 3000,
        };
        var writer = try ddsz.Participant.init(gpa, config);
        errdefer writer.deinit();
        const reader_dir = if (separate_registry) try std.fmt.allocPrint(gpa, "{s}/reader", .{dir}) else null;
        errdefer if (reader_dir) |value| gpa.free(value);
        config.local_ipc = reader_ipc;
        if (reader_dir) |value| config.local_ipc_registry_dir = value;
        const reader = try ddsz.Participant.init(gpa, config);
        return .{ .writer_participant = writer, .reader_participant = reader, .dir = dir, .reader_dir = reader_dir };
    }

    fn deinit(self: *Pair) void {
        self.reader_participant.deinit();
        self.writer_participant.deinit();
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        std.Io.Dir.cwd().deleteTree(threaded.io(), self.dir) catch {};
        if (self.reader_dir) |value| gpa.free(value);
        gpa.free(self.dir);
    }

    fn pump(self: *Pair, ms: i64) !void {
        const deadline = types.monotonicNanos() + ms * std.time.ns_per_ms;
        while (types.monotonicNanos() < deadline) {
            try self.writer_participant.step(1);
            try self.reader_participant.step(1);
        }
    }

    fn match(self: *Pair, writer: anytype, reader: anytype) !void {
        const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
        while (types.monotonicNanos() < deadline) {
            try self.pump(5);
            if (writer.matchedCount() > 0 and reader.matchedCount() > 0) return;
        }
        return error.Timeout;
    }
};

fn reject(_: ?*anyopaque, _: []const u8) bool {
    return false;
}

test "local IPC application polling yields one reader and drains the other" {
    const background = ddsz.dds.participant.local_background;
    const dir = try std.fmt.allocPrint(gpa, "/tmp/ddsz-reader-lease-{d}", .{std.os.linux.getpid()});
    defer gpa.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    var participant = try ddsz.Participant.init(gpa, .{
        .domain_id = 217,
        .interface_ip = .{ 127, 0, 0, 1 },
        .app_thread_data_poll = true,
        .local_ipc = true,
        .local_ipc_lean = true,
        .local_ipc_registry_dir = dir,
        .local_ipc_max_payload = 2 * 1024 * 1024,
        .local_ipc_zero_copy_threshold = 0,
    });
    defer participant.deinit();
    const bus = participant.local_bus.?;
    const Fixture = struct {
        const Writer = ddsz.dds.participant.LocalWriter;

        fn publish(p: *ddsz.Participant, writer: *Writer, bytes: []const u8) !void {
            var loan = p.tryLoan(writer, &.{}, @intCast(bytes.len)) orelse return error.NoNativeLoan;
            defer loan.discard();
            @memcpy(loan.payload[0..bytes.len], bytes);
            try loan.publish(@intCast(bytes.len));
        }
    };
    const policy: qos.Reliability = .{ .kind = .best_effort };
    const writer = try participant.createWriter("lease/application", "Raw", .{ .qos = .{ .reliability = policy } });
    const reader = try participant.createReader(writer.topic_name, "Raw", .{ .qos = .{ .reliability = policy } });
    const other_writer = try participant.createWriter("lease/background", "Raw", .{ .qos = .{ .reliability = policy } });
    const other_reader = try participant.createReader(other_writer.topic_name, "Raw", .{ .qos = .{ .reliability = policy } });

    try Fixture.publish(&participant, writer, "initial");
    {
        var loan = try reader.takeLoan(gpa, 1);
        defer reader.returnLoan(&loan, gpa);
        try std.testing.expectEqual(@as(usize, 1), loan.samples.len);
        try std.testing.expectEqualStrings("initial", loan.samples[0].payload);
    }
    try std.testing.expectEqual(@intFromPtr(reader), participant.application_poll.local_reader.load(.acquire));
    const expiry = participant.application_poll.local_until_ns.load(.acquire);
    try Fixture.publish(&participant, writer, "leased");
    try Fixture.publish(&participant, other_writer, "other");
    {
        // Exercise the actual drain with a deterministic lease boundary.
        participant.running.store(true, .release);
        defer participant.running.store(false, .release);
        try std.testing.expect(background.poll(&participant, bus, expiry - 1));
        try std.testing.expect(!reader.queue_nonempty.load(.acquire));
        try std.testing.expect(other_reader.queue_nonempty.load(.acquire));
        try std.testing.expectEqual(@as(i64, 1), background.wakeDelay(&participant, expiry - 1));
        try std.testing.expect(background.poll(&participant, bus, expiry));
        try std.testing.expect(reader.queue_nonempty.load(.acquire));
    }
    {
        var other = try other_reader.takeLoan(gpa, 1);
        defer other_reader.returnLoan(&other, gpa);
        try std.testing.expectEqual(@as(usize, 1), other.samples.len);
        try std.testing.expectEqualStrings("other", other.samples[0].payload);
        var leased = try reader.takeLoan(gpa, 1);
        defer reader.returnLoan(&leased, gpa);
        try std.testing.expectEqual(@as(usize, 1), leased.samples.len);
        try std.testing.expectEqualStrings("leased", leased.samples[0].payload);
    }
    participant.application_poll.claimLocalReader(reader);
    try Fixture.publish(&participant, writer, "foreground");
    try participant.step(0);
    try std.testing.expect(reader.queue_nonempty.load(.acquire));
    participant.destroyReader(reader);
    try std.testing.expectEqual(@as(usize, 0), participant.application_poll.local_reader.load(.acquire));
}

test "local IPC capability mixed switches preserve copy and loan delivery" {
    for ([_]bool{ true, false }, 0..) |writer_ipc, index| {
        var pair = try Pair.initSettings(220 + @as(u32, @intCast(index)), false, 0, writer_ipc, !writer_ipc, false);
        defer pair.deinit();
        const writer = try pair.writer_participant.createWriter("cap/mixed", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
        const reader = try pair.reader_participant.createReader("cap/mixed", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
        try pair.match(writer, reader);
        try writer.write("copy");
        try pair.pump(20);
        const first = reader.take(gpa) orelse return error.NoData;
        defer gpa.free(first.payload);
        try std.testing.expectEqualStrings("copy", first.payload);
        var loan = try writer.loan(&.{}, 4);
        @memcpy(loan.payload[0..4], "loan");
        try loan.publish(4);
        try pair.pump(20);
        const second = reader.take(gpa) orelse return error.NoData;
        defer gpa.free(second.payload);
        try std.testing.expectEqualStrings("loan", second.payload);
        try std.testing.expect(reader.take(gpa) == null);
        try std.testing.expectEqual(@as(u32, 1), writer.remote_matched);
        try std.testing.expectEqual(@as(u32, 1), reader.remote_matched.load(.acquire));
    }
}

test "local IPC capability requires the same registry segment" {
    var pair = try Pair.initSettings(222, false, 0, true, true, true);
    defer pair.deinit();
    const writer = try pair.writer_participant.createWriter("cap/registry", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const reader = try pair.reader_participant.createReader("cap/registry", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    try pair.match(writer, reader);
    try writer.write("registry");
    try pair.pump(20);
    const sample = reader.take(gpa) orelse return error.NoData;
    defer gpa.free(sample.payload);
    try std.testing.expectEqualStrings("registry", sample.payload);
    try std.testing.expect(reader.take(gpa) == null);
    try std.testing.expectEqual(@as(u32, 1), writer.remote_matched);
}

test "local IPC acceptance includes endpoints in one participant" {
    var pair = try Pair.init(223, false, 0);
    defer pair.deinit();
    const participant = &pair.writer_participant;
    const writer = try participant.createWriter("accept/in-process", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const reader = try participant.createReader("accept/in-process", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    try writer.write("same-participant");
    try participant.step(0);
    const sample = reader.take(gpa) orelse return error.NoData;
    defer gpa.free(sample.payload);
    try std.testing.expectEqualStrings("same-participant", sample.payload);
    try std.testing.expectEqual(@as(usize, 1), writer.matchedCount());
    try std.testing.expectEqual(@as(usize, 1), reader.matchedCount());
}

test "local IPC acceptance same participant reliable matches survive deletion" {
    var pair = try Pair.init(224, false, 0);
    defer pair.deinit();
    const participant = &pair.writer_participant;
    const writer = try participant.createWriter("accept/own-reliable", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable } } });
    const first = try participant.createReader("accept/own-reliable", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable } } });
    const second = try participant.createReader("accept/own-reliable", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable } } });
    try writer.write("loopback");
    try participant.step(0);
    try std.testing.expect(try writer.waitForAcknowledgments(0));
    for ([_]*ddsz.dds.participant.LocalReader{ first, second }) |reader| {
        const sample = reader.take(gpa) orelse return error.NoData;
        defer gpa.free(sample.payload);
        try std.testing.expectEqualStrings("loopback", sample.payload);
    }
    participant.destroyReader(first);
    try participant.step(0);
    try std.testing.expectEqual(@as(usize, 1), writer.matchedCount());
    participant.destroyWriter(writer);
    try participant.step(0);
    try std.testing.expectEqual(@as(usize, 0), second.matchedCount());
}

test "local IPC acceptance same participant fallback applies content filters" {
    var pair = try Pair.initSettings(225, false, 0, false, false, false);
    defer pair.deinit();
    const participant = &pair.writer_participant;
    const writer = try participant.createWriter("accept/own-filter", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const reader = try participant.createReader("accept/own-filter", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    reader.setFilter(null, reject);
    try writer.write("filtered");
    try std.testing.expect(reader.take(gpa) == null);
    reader.setFilter(null, null);
    try writer.write("accepted");
    const sample = reader.take(gpa) orelse return error.NoData;
    defer gpa.free(sample.payload);
    try std.testing.expectEqualStrings("accepted", sample.payload);
}

test "local IPC acceptance best effort fanout keeps loan readers distinct" {
    var pair = try Pair.init(226, false, 0);
    defer pair.deinit();
    const writer = try pair.writer_participant.createWriter("accept/be-fanout", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const first = try pair.reader_participant.createReader("accept/be-fanout", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const second = try pair.reader_participant.createReader("accept/be-fanout", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    try pair.match(writer, first);
    try pair.match(writer, second);
    try writer.write("fanout");
    for ([_]*ddsz.dds.participant.LocalReader{ first, second }) |reader| {
        var loan = try reader.takeLoan(gpa, 1);
        defer reader.returnLoan(&loan, gpa);
        try std.testing.expectEqual(@as(usize, 1), loan.samples.len);
        try std.testing.expectEqualStrings("fanout", loan.samples[0].payload);
    }
}

test "local IPC acceptance applies filters to copied and shared payloads" {
    for ([_]u32{ 0, 4096 }, 0..) |threshold, index| {
        var pair = try Pair.init(211 + @as(u32, @intCast(index)), false, threshold);
        defer pair.deinit();
        const writer = try pair.writer_participant.createWriter("accept/filter", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
        const reader = try pair.reader_participant.createReader("accept/filter", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
        // A null context is a valid filter; the function is the eligibility check.
        reader.setFilter(null, reject);
        try pair.match(writer, reader);
        try writer.write("must-be-filtered");
        try pair.pump(50);
        try std.testing.expectEqual(@as(u64, 1), pair.writer_participant.local_bus.?.published);
        try std.testing.expect(reader.take(gpa) == null);
        try std.testing.expect(reader.takeBorrowed() == null);
    }
}

test "local IPC acceptance enforces resource limits" {
    var pair = try Pair.init(213, false, 0);
    defer pair.deinit();
    const writer = try pair.writer_participant.createWriter("accept/limits", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    var reader_qos: qos.ReaderQos = .{ .reliability = .{ .kind = .best_effort } };
    reader_qos.resource_limits.max_samples = 1;
    reader_qos.history = .{ .kind = .keep_last, .depth = 1 };
    const reader = try pair.reader_participant.createReader("accept/limits", "Raw", .{ .qos = reader_qos });
    try pair.match(writer, reader);
    for (0..4) |_| {
        try writer.write("bounded");
        try pair.pump(5);
    }
    try std.testing.expectEqual(@as(u64, 4), pair.writer_participant.local_bus.?.published);
    var count: usize = 0;
    while (reader.take(gpa)) |sample| {
        gpa.free(sample.payload);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expect(reader.sample_rejected > 0);
}

test "local IPC acceptance rejects unmatched QoS and partitions" {
    var pair = try Pair.init(214, false, 0);
    defer pair.deinit();
    const writer = try pair.writer_participant.createWriter("accept/unmatched", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort }, .partition = "writer" } });
    const reader = try pair.reader_participant.createReader("accept/unmatched", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable }, .partition = "reader" } });
    try pair.pump(250);
    try std.testing.expectEqual(@as(usize, 0), writer.matchedCount());
    try writer.write("unmatched");
    try pair.pump(50);
    try std.testing.expect(reader.take(gpa) == null);
}

test "local IPC acceptance delivers once to both reliable readers" {
    var pair = try Pair.init(215, false, 0);
    defer pair.deinit();
    const writer = try pair.writer_participant.createWriter("accept/fanout", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable } } });
    const first = try pair.reader_participant.createReader("accept/fanout", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable } } });
    const second = try pair.reader_participant.createReader("accept/fanout", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable } } });
    try pair.match(writer, first);
    try pair.match(writer, second);
    try std.testing.expectEqual(@as(usize, 2), writer.matchedCount());
    try writer.write("every-reader");
    try pair.pump(100);
    for ([_]*ddsz.dds.participant.LocalReader{ first, second }) |reader| {
        var loan = try reader.takeLoan(gpa, 8);
        defer reader.returnLoan(&loan, gpa);
        try std.testing.expectEqual(@as(usize, 1), loan.samples.len);
        try std.testing.expectEqualStrings("every-reader", loan.samples[0].payload);
        try std.testing.expectEqual(@as(usize, 0), reader.arena.items.len);
    }
    try std.testing.expect(try writer.waitForAcknowledgments(1000));
}

test "local IPC acceptance preserves keyed data and dispose state" {
    var pair = try Pair.init(216, false, 0);
    defer pair.deinit();
    const writer = try pair.writer_participant.createWriter("accept/key", "Raw", .{ .with_key = true, .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const reader = try pair.reader_participant.createReader("accept/key", "Raw", .{ .with_key = true, .qos = .{ .reliability = .{ .kind = .best_effort } } });
    try pair.match(writer, reader);
    const key = [_]u8{7} ** 16;
    try writer.writeKeyed("keyed", key);
    try pair.pump(20);
    const sample = reader.take(gpa) orelse return error.NoData;
    defer gpa.free(sample.payload);
    try std.testing.expectEqualSlices(u8, &key, &sample.key_hash.?);
    try pair.writer_participant.writeUserControl(writer, "keyed", key, 1);
    try pair.pump(20);
    const disposed = reader.take(gpa) orelse return error.NoData;
    defer gpa.free(disposed.payload);
    try std.testing.expect(!disposed.valid);
    try std.testing.expectEqual(ddsz.dds.participant.InstanceState.disposed, disposed.instance_state);
}

test "local IPC acceptance enforces source order" {
    var pair = try Pair.init(217, false, 0);
    defer pair.deinit();
    const writer = try pair.writer_participant.createWriter("accept/order", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort }, .destination_order = .source } });
    const reader = try pair.reader_participant.createReader("accept/order", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort }, .destination_order = .source } });
    try pair.match(writer, reader);
    writer.source_timestamp_override = .{ .seconds = 10, .fraction = 0 };
    try writer.write("newer");
    try pair.pump(10);
    writer.source_timestamp_override = .{ .seconds = 9, .fraction = 0 };
    try writer.write("older");
    try pair.pump(10);
    const sample = reader.take(gpa) orelse return error.NoData;
    defer gpa.free(sample.payload);
    try std.testing.expectEqualStrings("newer", sample.payload);
    try std.testing.expect(reader.take(gpa) == null);
}

test "local IPC acceptance applies time filters and source lifespan" {
    var pair = try Pair.init(218, false, 0);
    defer pair.deinit();
    const writer = try pair.writer_participant.createWriter("accept/time", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort }, .lifespan = types.Duration.fromMillis(100) } });
    const reader = try pair.reader_participant.createReader("accept/time", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort }, .time_based_filter = types.Duration.fromMillis(100) } });
    try pair.match(writer, reader);
    var expired = types.Timestamp.now();
    expired.seconds -= 5;
    try writer.writeAt("expired-at-source", expired);
    try pair.pump(5);
    try std.testing.expect(reader.take(gpa) == null);
    try writer.write("first");
    try pair.pump(5);
    try writer.write("too-soon");
    try pair.pump(5);
    const sample = reader.take(gpa) orelse return error.NoData;
    defer gpa.free(sample.payload);
    try std.testing.expectEqualStrings("first", sample.payload);
    try std.testing.expect(reader.take(gpa) == null);
}

test "local IPC acceptance holds coherent members until end marker" {
    var pair = try Pair.init(219, false, 0);
    defer pair.deinit();
    const writer = try pair.writer_participant.createWriter("accept/coherent", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable }, .presentation = .{ .coherent_access = true } } });
    const reader = try pair.reader_participant.createReader("accept/coherent", "Raw", .{ .qos = .{ .reliability = .{ .kind = .reliable }, .presentation = .{ .coherent_access = true } } });
    try pair.match(writer, reader);
    try writer.beginCoherentSet();
    try writer.write("member-one");
    try pair.pump(5);
    try std.testing.expect(reader.take(gpa) == null);
    try writer.write("member-two");
    try pair.pump(5);
    try std.testing.expect(reader.take(gpa) == null);
    try writer.endCoherentSet();
    try pair.pump(50);
    const first = reader.take(gpa) orelse return error.NoData;
    defer gpa.free(first.payload);
    const second = reader.take(gpa) orelse return error.NoData;
    defer gpa.free(second.payload);
    try std.testing.expectEqualStrings("member-one", first.payload);
    try std.testing.expectEqualStrings("member-two", second.payload);
    try std.testing.expect(reader.take(gpa) == null);
}

test "local IPC reliable overlap delivers each identity once to both readers" {
    var pair = try Pair.init(219, false, 0);
    defer pair.deinit();
    pair.reader_participant.config.app_thread_data_poll = true;
    const options: ddsz.dds.qos.Reliability = .{ .kind = .reliable };
    const writer = try pair.writer_participant.createWriter("accept/reliable-overlap", "Raw", .{ .qos = .{ .reliability = options } });
    const first = try pair.reader_participant.createReader("accept/reliable-overlap", "Raw", .{ .qos = .{ .reliability = options } });
    const second = try pair.reader_participant.createReader("accept/reliable-overlap", "Raw", .{ .qos = .{ .reliability = options } });
    try pair.match(writer, first);
    try pair.match(writer, second);
    try pair.pump(250);
    try std.testing.expectEqual(@as(usize, 2), writer.matchedCount());

    const bus = pair.writer_participant.local_bus.?;
    const reader_bus = pair.reader_participant.local_bus.?;
    const tx = struct {
        fn rtps(pair_ptr: *Pair, writer_ptr: *ddsz.dds.participant.LocalWriter, seq: types.SequenceNumber, payload: []const u8) !void {
            var packet: std.ArrayList(u8) = .empty;
            defer packet.deinit(gpa);
            var builder = try ddsz.rtps.wire.Builder.init(gpa, &packet, pair_ptr.writer_participant.guid_prefix, .little);
            try builder.addData(types.EntityId.unknown, writer_ptr.guid.entity, seq, null, payload, false);
            var sock = try ddsz.transport.Socket.open(.{ .ip = .{ 0, 0, 0, 0 }, .port = 0 }, .{});
            defer sock.close();
            try sock.sendTo(.{ .ip = pair_ptr.reader_participant.local_ip, .port = pair_ptr.reader_participant.ports.unicast_user }, packet.items);
        }

        fn receiveRtps(participant: *ddsz.Participant, readers: []const *ddsz.dds.participant.LocalReader) !void {
            const deadline = types.monotonicNanos() + std.time.ns_per_s;
            while (types.monotonicNanos() < deadline) {
                if (participant.pollUserData()) {
                    if (readers.len == 0) return;
                    for (readers) |reader| {
                        if (!reader.queue_nonempty.load(.acquire)) break;
                    } else return;
                }
                std.Thread.yield() catch {};
            }
            return error.RtpsDatagramNotSeen;
        }

        fn exactlyOnce(readers: []const *ddsz.dds.participant.LocalReader, seq: types.SequenceNumber, payload: []const u8) !void {
            for (readers) |reader| {
                var loan = try reader.takeLoan(gpa, 8);
                defer reader.returnLoan(&loan, gpa);
                try std.testing.expectEqual(@as(usize, 1), loan.samples.len);
                try std.testing.expectEqual(seq, loan.samples[0].sn);
                try std.testing.expectEqualSlices(u8, payload, loan.samples[0].payload);
            }
        }
    };
    const readers = [_]*ddsz.dds.participant.LocalReader{ first, second };
    const native_payload = [_]u8{ 0, 1, 0, 0, 'i', 'p', 'c', '1' };
    const udp_payload = [_]u8{ 0, 1, 0, 0, 'u', 'd', 'p', '2' };
    const written = bus.published;
    const shared_before = reader_bus.received;
    const ipc_identity = try writer.writeWithIdentity(&native_payload);
    try std.testing.expectEqual(written + 1, bus.published);
    try std.testing.expect(reader_bus.poll());
    try std.testing.expectEqual(shared_before + 2, reader_bus.received);
    try tx.exactlyOnce(&readers, ipc_identity.sequence_number, &native_payload);
    try tx.rtps(&pair, writer, ipc_identity.sequence_number, &native_payload);
    try tx.receiveRtps(&pair.reader_participant, &.{});
    try pair.pump(50);
    for (readers) |reader| try std.testing.expect(!reader.queue_nonempty.load(.acquire));

    // Pump only the user socket until both readers queue the RTPS sample.
    // The matching SHM records remain available until the explicit bus poll.
    const udp_identity = try writer.writeWithIdentity(&udp_payload);
    try std.testing.expectEqual(written + 2, bus.published);
    for (readers) |reader| try std.testing.expect(!reader.queue_nonempty.load(.acquire));
    try tx.rtps(&pair, writer, udp_identity.sequence_number, &udp_payload);
    try tx.receiveRtps(&pair.reader_participant, &readers);
    try std.testing.expectEqual(shared_before + 2, reader_bus.received);
    try tx.exactlyOnce(&readers, udp_identity.sequence_number, &udp_payload);
    _ = reader_bus.poll();
    try pair.pump(50);
    for (readers) |reader| try std.testing.expect(!reader.queue_nonempty.load(.acquire));
}
