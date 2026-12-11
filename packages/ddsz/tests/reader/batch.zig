//! Large shared-memory batches and their view lifetime.
const std = @import("std");
const ddsz = @import("ddsz");
const types = ddsz.rtps.types;
const gpa = std.testing.allocator;

const Counter = @import("../support/counting_allocator.zig").Counter;

fn match(sender: *ddsz.Participant, receiver: *ddsz.Participant, writer: anytype, reader: anytype) !void {
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try sender.step(1);
        try receiver.step(1);
        if (reader.matchedCount() > 0) {
            for (writer.matched.items) |endpoint| {
                if (endpoint.guid.eql(reader.guid)) return;
            }
        }
    }
    return error.Timeout;
}

fn largeBatch(domain: u32, initial_payload: u32, grow: bool, counter: ?*Counter) !void {
    const task_allocator = if (counter) |value| value.allocator() else gpa;
    const dir = try std.fmt.allocPrint(task_allocator, "/tmp/ddsz-batch-{d}-{d}", .{ std.os.linux.getpid(), domain });
    defer task_allocator.free(dir);
    defer {
        var threaded: std.Io.Threaded = .init(task_allocator, .{});
        defer threaded.deinit();
        std.Io.Dir.cwd().deleteTree(threaded.io(), dir) catch {};
    }
    const config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .local_ipc = true,
        .local_ipc_lean = true,
        .local_ipc_grow = grow,
        .local_ipc_registry_dir = dir,
        .local_ipc_max_payload = initial_payload,
        .local_ipc_zero_copy_threshold = 0,
        .announce_interval_ms = 100,
    };
    var sender = try ddsz.Participant.init(task_allocator, config);
    defer sender.deinit();
    var receiver = try ddsz.Participant.init(task_allocator, config);
    defer receiver.deinit();
    const writer = try sender.createWriter("batch/large", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const reader = try receiver.createReader("batch/large", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    try match(&sender, &receiver, writer, reader);
    const first_payload = try task_allocator.alloc(u8, 64 * 1024);
    defer task_allocator.free(first_payload);
    const second_payload = try task_allocator.alloc(u8, 64 * 1024);
    defer task_allocator.free(second_payload);
    @memset(first_payload, 0x11);
    @memset(second_payload, 0x22);
    try writer.writeBatch(&.{ first_payload, second_payload });
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    var first = try reader.takeLoan(task_allocator, 1);
    while (first.samples.len == 0 and types.monotonicNanos() < deadline) {
        reader.returnLoan(&first, task_allocator);
        try receiver.step(0);
        first = try reader.takeLoan(task_allocator, 1);
    }
    defer reader.returnLoan(&first, task_allocator);
    var second = try reader.takeLoan(task_allocator, 1);
    defer reader.returnLoan(&second, task_allocator);
    try std.testing.expectEqual(@as(usize, 1), first.samples.len);
    try std.testing.expectEqual(@as(usize, 1), second.samples.len);
    try std.testing.expectEqualSlices(u8, first_payload, first.samples[0].payload);
    try std.testing.expectEqualSlices(u8, second_payload, second.samples[0].payload);
    try std.testing.expectEqual(@as(usize, 0), reader.arena.items.len);
    try std.testing.expect(first.ipc_held[0] == second.ipc_held[0]);
    try std.testing.expectEqual(@as(u64, 2), sender.local_bus.?.published);
    try std.testing.expectEqual(@as(u64, 2), receiver.local_bus.?.received);
    reader.returnLoan(&second, task_allocator);
    var blocked = try writer.loan(&.{}, 4);
    defer blocked.discard();
    try std.testing.expect(blocked.bus == null);
    try std.testing.expectEqualSlices(u8, first_payload, first.samples[0].payload);
    reader.returnLoan(&first, task_allocator);
    var available = try writer.loan(&.{}, 4);
    defer available.discard();
    try std.testing.expect(available.bus != null);
    available.discard();
    if (counter) |value| {
        if (grow) {
            // Warm generation announcements and any initial RTPS fallback
            // before measuring the steady native path.
            const announce = types.monotonicNanos() + 150 * std.time.ns_per_ms;
            while (types.monotonicNanos() < announce) {
                try sender.step(1);
                try receiver.step(1);
            }
        }
        value.calls.store(0, .release);
        for (0..32) |_| {
            try writer.writeBatch(&.{ first_payload, second_payload });
            var a = try reader.takeLoan(task_allocator, 1);
            var b = try reader.takeLoan(task_allocator, 1);
            try std.testing.expectEqual(@as(usize, 1), a.samples.len);
            try std.testing.expectEqual(@as(usize, 1), b.samples.len);
            reader.returnLoan(&a, task_allocator);
            reader.returnLoan(&b, task_allocator);
        }
        for (0..32) |_| {
            var native = try writer.loan(&.{}, 4);
            try std.testing.expect(native.bus != null);
            @memcpy(native.payload, "pin!");
            try native.publish(4);
            var view = try reader.takeLoan(task_allocator, 1);
            try std.testing.expectEqual(@as(usize, 1), view.samples.len);
            try std.testing.expectEqualStrings("pin!", view.samples[0].payload);
            reader.returnLoan(&view, task_allocator);
        }
        try std.testing.expectEqual(@as(usize, 0), value.calls.load(.acquire));
    }
}

test "shared batch loan preserves unkeyed ranks across a partially taken prefix" {
    const dir = try std.fmt.allocPrint(gpa, "/tmp/ddsz-batch-rank-{d}", .{std.os.linux.getpid()});
    defer gpa.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    const config = ddsz.ParticipantConfig{
        .domain_id = 216,
        .interface_ip = .{ 127, 0, 0, 1 },
        .local_ipc = true,
        .local_ipc_registry_dir = dir,
        .local_ipc_zero_copy_threshold = 0,
        .announce_interval_ms = 100,
    };
    var sender = try ddsz.Participant.init(gpa, config);
    defer sender.deinit();
    var receiver = try ddsz.Participant.init(gpa, config);
    defer receiver.deinit();
    const options = ddsz.dds.qos.Reliability{ .kind = .best_effort };
    const history = ddsz.dds.qos.History{ .kind = .keep_all };
    const writer = try sender.createWriter("batch/ranks", "Raw", .{ .qos = .{ .reliability = options, .history = history } });
    const reader = try receiver.createReader("batch/ranks", "Raw", .{ .qos = .{ .reliability = options, .history = history } });
    try match(&sender, &receiver, writer, reader);
    const payloads = [_][]const u8{ "first", "second", "third", "fourth", "fifth", "sixth" };
    try writer.writeBatch(&payloads);
    try receiver.step(0);
    try std.testing.expectEqual(@as(u64, payloads.len), receiver.local_bus.?.received);

    var first = try reader.takeLoan(gpa, 2);
    defer reader.returnLoan(&first, gpa);
    var second = try reader.takeLoan(gpa, 4);
    defer reader.returnLoan(&second, gpa);
    try std.testing.expectEqual(@as(usize, 2), first.samples.len);
    try std.testing.expectEqual(@as(usize, 4), second.samples.len);
    for (payloads, 0..) |payload, i| {
        const sample = if (i < 2) first.samples[i] else second.samples[i - 2];
        try std.testing.expectEqualStrings(payload, sample.payload);
        try std.testing.expectEqual(@as(u32, @intCast(payloads.len - i - 1)), sample.sample_rank);
        try std.testing.expectEqual(@as(u32, 0), sample.instance_rank);
        try std.testing.expectEqual(@as(i32, 0), sample.generation_rank);
    }
    try std.testing.expectEqual(@as(usize, 0), reader.arena.items.len);
    try std.testing.expectEqual(@as(u32, 0), reader.unkeyed_queued);
}

test "large batch stays shared and single-sample loans retain its block" {
    try largeBatch(163, 128 * 1024, false, null);
}

test "large batch grows when its first record exceeds the initial block" {
    try largeBatch(164, 1024, true, null);
}

test "large batch publish and loan paths allocate nothing after setup" {
    var counter = Counter{ .backing = gpa };
    try largeBatch(166, 128 * 1024, false, &counter);
    try largeBatch(176, 1024, true, &counter);
}

test "large batch RTPS fallback propagates unsupported sample errors" {
    var participant = try ddsz.Participant.init(gpa, .{
        .domain_id = 165,
        .max_datagram_bytes = 4096,
        .fragment_size = 1024,
        .max_sample_size = 4096,
    });
    defer participant.deinit();
    const writer = try participant.createWriter("batch/error", "Raw", .{ .qos = .{ .reliability = .{ .kind = .best_effort } } });
    const payload = try gpa.alloc(u8, 4097);
    defer gpa.free(payload);
    @memset(payload, 7);
    try std.testing.expectError(error.Overflow, writer.writeBatch(&.{payload}));
}

test "large batch delivers fragmented RTPS to a peer without IPC" {
    var sender = try ddsz.Participant.init(gpa, .{
        .domain_id = 168,
        .local_ipc = true,
        .max_datagram_bytes = 4096,
        .fragment_size = 1024,
        .max_sample_size = 32768,
        .announce_interval_ms = 100,
    });
    defer sender.deinit();
    var receiver = try ddsz.Participant.init(gpa, .{
        .domain_id = 168,
        .max_datagram_bytes = 4096,
        .fragment_size = 1024,
        .max_sample_size = 32768,
        .announce_interval_ms = 100,
    });
    defer receiver.deinit();
    const writer = try sender.createWriter("batch/fragmented", "Raw", .{});
    const reader = try receiver.createReader("batch/fragmented", "Raw", .{});
    try match(&sender, &receiver, writer, reader);
    const first = try gpa.alloc(u8, 16384);
    defer gpa.free(first);
    const second = try gpa.alloc(u8, 8192);
    defer gpa.free(second);
    @memset(first, 0x71);
    @memset(second, 0x83);
    const payloads: [3][]const u8 = .{ first, second, "last" };
    try writer.writeBatch(&payloads);
    var count: usize = 0;
    const deadline = types.monotonicNanos() + 3 * std.time.ns_per_s;
    while (count < payloads.len and types.monotonicNanos() < deadline) {
        try sender.step(1);
        try receiver.step(1);
        while (reader.take(gpa)) |sample| {
            defer gpa.free(sample.payload);
            try std.testing.expect(count < payloads.len);
            try std.testing.expectEqualSlices(u8, payloads[count], sample.payload);
            count += 1;
        }
    }
    try std.testing.expectEqual(payloads.len, count);
    try std.testing.expect(reader.take(gpa) == null);
}

test "large batch write-loan fallback returns errors and closes the loan" {
    const config = ddsz.ParticipantConfig{
        .domain_id = 169,
        .local_ipc = true,
        .local_ipc_max_payload = 8192,
        .max_datagram_bytes = 4096,
        .fragment_size = 1024,
        .max_sample_size = 4096,
        .announce_interval_ms = 100,
    };
    var sender = try ddsz.Participant.init(gpa, config);
    defer sender.deinit();
    var receiver_config = config;
    receiver_config.local_ipc = false;
    var receiver = try ddsz.Participant.init(gpa, receiver_config);
    defer receiver.deinit();
    const writer = try sender.createWriter("batch/loan-error", "Raw", .{});
    // Keep an IPC subscriber alongside the RTPS-only peer, so the writer
    // exercises a native loan rather than the intentional heap fallback.
    const local_reader = try sender.createReader("batch/loan-error", "Raw", .{});
    const reader = try receiver.createReader("batch/loan-error", "Raw", .{});
    try match(&sender, &receiver, writer, reader);
    var loan = try writer.loan(&.{}, 4097);
    defer loan.discard();
    try std.testing.expect(loan.bus != null);
    @memset(loan.payload, 0x25);
    try std.testing.expectError(error.Overflow, loan.publish(4097));
    try std.testing.expect(loan.done);
    try std.testing.expect(loan.bus.?.sample.state == .cancelled);
    try sender.step(0);
    try std.testing.expect(local_reader.take(gpa) == null);
}

test "large batch holder pool supports concurrent direct-loan returns" {
    const dir = try std.fmt.allocPrint(gpa, "/tmp/ddsz-holder-{d}", .{std.os.linux.getpid()});
    defer gpa.free(dir);
    defer {
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        std.Io.Dir.cwd().deleteTree(threaded.io(), dir) catch {};
    }
    const config = ddsz.ParticipantConfig{ .domain_id = 167, .local_ipc = true, .local_ipc_lean = true, .local_ipc_registry_dir = dir, .announce_interval_ms = 100 };
    var sender = try ddsz.Participant.init(gpa, config);
    defer sender.deinit();
    var receiver = try ddsz.Participant.init(gpa, config);
    defer receiver.deinit();
    const options: ddsz.dds.participant.WriterOptions = .{ .qos = .{ .reliability = .{ .kind = .best_effort } } };
    const reader_options: ddsz.dds.participant.ReaderOptions = .{ .qos = .{ .reliability = .{ .kind = .best_effort } } };
    const a_writer = try sender.createWriter("holder/a", "Raw", options);
    const b_writer = try sender.createWriter("holder/b", "Raw", options);
    const a_reader = try receiver.createReader("holder/a", "Raw", reader_options);
    const b_reader = try receiver.createReader("holder/b", "Raw", reader_options);
    try match(&sender, &receiver, a_writer, a_reader);
    try match(&sender, &receiver, b_writer, b_reader);
    const Return = struct {
        fn run(reader: *ddsz.dds.participant.LocalReader, loan: *ddsz.dds.reader.Loan) void {
            reader.returnLoan(loan, gpa);
        }
    };
    for (0..32) |_| {
        try a_writer.write("one!");
        try b_writer.write("two!");
        var a = try a_reader.takeLoan(gpa, 1);
        var b = try b_reader.takeLoan(gpa, 1);
        try std.testing.expect(a.unlocked and b.unlocked);
        const a_thread = try std.Thread.spawn(.{}, Return.run, .{ a_reader, &a });
        const b_thread = try std.Thread.spawn(.{}, Return.run, .{ b_reader, &b });
        a_thread.join();
        b_thread.join();
        try std.testing.expectEqual(receiver.ipc_pool.items.len, receiver.ipc_free.items.len);
    }
}
