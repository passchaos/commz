//! Multi-process and control-plane integration tests.
//!
//! These tests exercise the real boundary: memfd transfer via `SCM_RIGHTS`,
//! fork, cross-process publish/take, owner crash + stale reclaim, and
//! descriptor-leak resistance on hostile control records.

const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const commz = @import("commz");

const control = commz.ipc.control;
const Topic = commz.shm.Topic;

const test_config: commz.shm.topic.CreateConfig = .{
    .name = "it-topic",
    .block_size = 1024,
    .block_count = 16,
    .ring_capacity = 8,
};

fn offerFor(topic: *Topic) !control.ControlMessage {
    const header = topic.segment.header;
    const layout = try commz.abi.Layout.compute(
        header.block_size,
        header.block_count,
        header.ring_capacity,
        header.max_subscribers,
        header.history_depth,
        header.user_header_bytes,
        header.payload_alignment,
        std.heap.page_size_min,
    );
    var message = try control.ControlMessage.initOffer(
        topic.name(),
        topic.segmentId(),
        layout,
        header.block_size,
        header.block_count,
        header.ring_capacity,
        header.generation,
    );
    message.setFanout(header.max_subscribers, header.history_depth);
    message.setPayloadLayout(header.user_header_bytes, header.payload_alignment);
    return message;
}

fn waitFor(pid: std.c.pid_t) c_int {
    var status: c_int = -1;
    _ = std.c.waitpid(pid, &status, 0);
    return status;
}

fn countOpenFds() usize {
    // Linux exposes the descriptor table through procfs; macOS through
    // /dev/fd. Falling back to 0 would make the leak assertions vacuous.
    const path = if (builtin.os.tag == .linux) "/proc/self/fd" else "/dev/fd";
    const dir = std.c.opendir(path) orelse return 0;
    defer _ = std.c.closedir(dir);
    var count: usize = 0;
    while (std.c.readdir(dir)) |entry| {
        const name = entry.name[0..];
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        count += 1;
    }
    return count;
}

/// Create a descriptor suitable for SCM_RIGHTS tests. Linux uses memfd;
/// other Unixes use an unlinked temporary file.
fn createTestFd(name: []const u8) !posix.fd_t {
    if (builtin.os.tag == .linux) {
        return posix.memfd_create(name, posix.MFD.CLOEXEC);
    }
    var path_buf: [160]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&path_buf, "/tmp/{s}-{d}-{x}", .{
        name,
        std.c.getpid(),
        commz.platform.randomU32(),
    });
    const flags: std.c.O = .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd = std.c.open(path.ptr, flags, @as(c_uint, 0o600));
    if (fd < 0) return error.CreateFailed;
    _ = std.c.unlink(path.ptr);
    return fd;
}

test "integration: SCM_RIGHTS transfers a live segment to a forked child" {
    var topic = try Topic.create(std.testing.allocator, test_config);
    defer topic.deinit();

    var pair = try control.socketPair();
    const pid = std.c.fork();
    if (pid < 0) {
        pair[0].close();
        pair[1].close();
        return error.ForkFailed;
    }

    if (pid == 0) {
        pair[0].close();
        const offer = pair[1].receiveOffer() catch std.c._exit(10);
        var attached = Topic.attach(std.heap.c_allocator, offer.fd, .{}) catch std.c._exit(11);
        const name_ok = std.mem.eql(u8, attached.name(), offer.name());
        const id_ok = attached.segmentId() == offer.message.segment_id;
        const blocks_ok = attached.stats().block_count == 16;
        attached.deinit();
        pair[1].close();
        if (name_ok and id_ok and blocks_ok) std.c._exit(0);
        if (!name_ok) std.c._exit(12);
        if (!id_ok) std.c._exit(13);
        std.c._exit(14);
    }

    pair[1].close();
    defer pair[0].close();

    const offer = try offerFor(topic);
    try pair[0].sendOffer(offer, topic.segmentFd());
    const status = waitFor(pid);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "integration: child publishes into the parent's segment" {
    var topic = try Topic.create(std.testing.allocator, test_config);
    defer topic.deinit();

    var pair = try control.socketPair();
    const pid = std.c.fork();
    if (pid < 0) {
        pair[0].close();
        pair[1].close();
        return error.ForkFailed;
    }

    if (pid == 0) {
        pair[0].close();
        const offer = pair[1].receiveOffer() catch std.c._exit(20);
        var child_topic = Topic.attach(std.heap.c_allocator, offer.fd, .{}) catch std.c._exit(21);
        var publisher = child_topic.publisher();
        const result = publisher.publishSlice("from-child") catch std.c._exit(22);
        const ok = switch (result) {
            .published => true,
            else => false,
        };
        child_topic.deinit();
        pair[1].close();
        std.c._exit(if (ok) 0 else 23);
    }

    pair[1].close();
    defer pair[0].close();

    const offer = try offerFor(topic);
    try pair[0].sendOffer(offer, topic.segmentFd());
    try std.testing.expectEqual(@as(c_int, 0), waitFor(pid));

    var subscriber = topic.subscriber();
    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqualStrings("from-child", received.payload);
    try std.testing.expectEqual(@as(u64, 0), topic.stats().queued);
}

test "integration: child publish wakes parent takeBlocking" {
    var topic = try Topic.create(std.testing.allocator, test_config);
    defer topic.deinit();

    var pair = try control.socketPair();
    const pid = std.c.fork();
    if (pid < 0) {
        pair[0].close();
        pair[1].close();
        return error.ForkFailed;
    }

    if (pid == 0) {
        pair[0].close();
        const offer = pair[1].receiveOffer() catch std.c._exit(50);
        var child_topic = Topic.attach(std.heap.c_allocator, offer.fd, .{}) catch std.c._exit(51);
        // Give the parent time to enter takeBlocking before publishing.
        commz.platform.sleepNanos(5_000_000);
        var publisher = child_topic.publisher();
        const result = publisher.publishSlice("wake-cross") catch std.c._exit(52);
        const ok = switch (result) {
            .published => true,
            else => false,
        };
        child_topic.deinit();
        pair[1].close();
        std.c._exit(if (ok) 0 else 53);
    }

    pair[1].close();
    defer pair[0].close();

    const offer = try offerFor(topic);
    try pair[0].sendOffer(offer, topic.segmentFd());

    var subscriber = topic.subscriber();
    const start = commz.platform.epochNanos();
    var received = (try subscriber.takeBlocking(1_000_000_000)) orelse return error.MissingSample;
    defer received.release();
    try std.testing.expectEqualStrings("wake-cross", received.payload);
    try std.testing.expect(commz.platform.epochNanos() - start >= 1_000_000);
    try std.testing.expectEqual(@as(c_int, 0), waitFor(pid));
}

test "integration: crashed owner segment is reclaimed and usable" {
    var pair = try control.socketPair();
    const pid = std.c.fork();
    if (pid < 0) {
        pair[0].close();
        pair[1].close();
        return error.ForkFailed;
    }

    if (pid == 0) {
        pair[0].close();
        var child_topic = Topic.create(std.heap.c_allocator, test_config) catch std.c._exit(30);
        const offer = offerFor(child_topic) catch std.c._exit(31);
        pair[1].sendOffer(offer, child_topic.segmentFd()) catch std.c._exit(32);
        // Simulate a crash: no release, no deinit, no stale marker.
        std.c._exit(33);
    }

    pair[1].close();
    defer pair[0].close();

    var offer = try pair[0].receiveOffer();
    try std.testing.expectEqual(@as(c_int, 33 << 8), waitFor(pid));

    var topic = try Topic.attach(std.testing.allocator, offer.fd, .{});
    defer topic.deinit();
    offer.fd = -1; // ownership moved to the topic

    try std.testing.expect(topic.segment.isStale());
    const before = topic.stats();
    try topic.reclaim(false);
    const after = topic.stats();
    try std.testing.expect(after.segment_generation != before.segment_generation);
    try std.testing.expectEqual(after.block_count, after.free_blocks);
    try std.testing.expectEqual(@as(u64, 0), after.queued);

    var publisher = topic.publisher();
    try std.testing.expectEqual(commz.shm.PublishResult.published, try publisher.publishSlice("after-reclaim"));
    var subscriber = topic.subscriber();
    var received = (try subscriber.take()).?;
    defer received.release();
    try std.testing.expectEqualStrings("after-reclaim", received.payload);
}

test "integration: UDS server/client path transfers a segment" {
    var path_buffer: [108]u8 = undefined;
    const pid = std.c.getpid();
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-it-{d}.sock", .{pid});

    var server = try control.Server.init(path);
    defer server.deinit();

    var client = try control.connect(path);
    defer client.close();
    var accepted = try server.accept();
    defer accepted.close();

    var topic = try Topic.create(std.testing.allocator, test_config);
    defer topic.deinit();

    const offer = try offerFor(topic);
    try client.sendOffer(offer, topic.segmentFd());
    var received = try accepted.receiveOffer();
    defer received.close();
    try std.testing.expectEqualStrings("it-topic", received.name());
}

test "integration: live server path is not hijacked and stale paths are replaced" {
    var path_buffer: [108]u8 = undefined;
    const pid = std.c.getpid();
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-live-{d}.sock", .{pid});

    var first = try control.Server.init(path);
    defer first.deinit();
    try std.testing.expectError(error.AddressInUse, control.Server.init(path));
    var probe = try control.connect(path);
    probe.close();

    // Close the listening fd without unlinking the path to simulate a crash.
    _ = std.c.close(first.fd);
    first.fd = -1;

    var replacement = try control.Server.init(path);
    defer replacement.deinit();
    var client = try control.connect(path);
    client.close();
}

fn rawSendWithFds(sock: posix.fd_t, message: control.ControlMessage, fds: []const posix.fd_t) !void {
    const cmsg_align = @alignOf(std.posix.system.cmsghdr);
    const data_offset = std.mem.alignForward(usize, @sizeOf(std.posix.system.cmsghdr), cmsg_align);
    const payload_bytes = fds.len * @sizeOf(posix.fd_t);
    var control_bytes: [64]u8 align(cmsg_align) = undefined;
    @memset(&control_bytes, 0);

    const cmsg: *std.posix.system.cmsghdr = @ptrCast(@alignCast(&control_bytes));
    cmsg.* = .{
        .len = @intCast(data_offset + payload_bytes),
        .level = std.posix.system.SOL.SOCKET,
        .type = std.posix.system.SCM.RIGHTS,
    };
    var index: usize = 0;
    while (index < fds.len) : (index += 1) {
        const slot: *posix.fd_t = @ptrCast(@alignCast(control_bytes[data_offset + index * @sizeOf(posix.fd_t) ..].ptr));
        slot.* = fds[index];
    }

    var iovec = [_]posix.iovec_const{.{
        .base = @ptrCast(&message),
        .len = @sizeOf(control.ControlMessage),
    }};
    var header: std.posix.system.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iovec,
        .iovlen = iovec.len,
        .control = &control_bytes,
        .controllen = @intCast(data_offset + payload_bytes),
        .flags = 0,
    };
    if (std.c.sendmsg(sock, &header, 0) < 0) return error.SendFailed;
}

test "integration: hostile descriptor counts do not leak fds" {
    const baseline = countOpenFds();
    var iteration: usize = 0;
    while (iteration < 64) : (iteration += 1) {
        var pair = try control.socketPair();
        defer pair[0].close();
        defer pair[1].close();

        const fd_a = try createTestFd("commz-leak-a");
        defer _ = std.c.close(fd_a);
        const fd_b = try createTestFd("commz-leak-b");
        defer _ = std.c.close(fd_b);

        var message = control.ControlMessage{};
        message.kind = @intFromEnum(control.Kind.heartbeat);
        message.fd_count = 2; // non-fd record with descriptors attached
        @memcpy(message.name[0..7], "leak-me");
        try rawSendWithFds(pair[0].fd, message, &.{ fd_a, fd_b });
        // The record itself is invalid for a non-fd kind. The receiver must
        // reject it and close both descriptors.
        var rejected = false;
        if (pair[1].receive()) |_| {
            return error.ExpectedReject;
        } else |err| {
            rejected = err == error.UnexpectedDescriptor or err == error.TooManyDescriptors or err == error.ControlTruncated;
        }
        try std.testing.expect(rejected);
    }
    try std.testing.expectEqual(baseline, countOpenFds());
}

test "integration: truncated descriptor batches do not leak fds" {
    const baseline = countOpenFds();
    var iteration: usize = 0;
    while (iteration < 64) : (iteration += 1) {
        var pair = try control.socketPair();
        defer pair[0].close();
        defer pair[1].close();

        var fds: [control.max_fds + 1]posix.fd_t = undefined;
        var created: usize = 0;
        defer {
            for (fds[0..created]) |fd| _ = std.c.close(fd);
        }
        for (&fds) |*fd| {
            fd.* = try createTestFd("commz-leak-many");
            created += 1;
        }

        var message = control.ControlMessage{};
        message.kind = @intFromEnum(control.Kind.fd_offer);
        message.fd_count = @intCast(fds.len);
        message.fd_kind = control.FdKind.generic;
        @memcpy(message.name[0..7], "too-mny");
        try rawSendWithFds(pair[0].fd, message, &fds);
        var rejected = false;
        if (pair[1].receiveFds()) |_| {
            return error.ExpectedReject;
        } else |err| {
            rejected = err == error.TooManyDescriptors or err == error.ControlTruncated;
        }
        try std.testing.expect(rejected);
    }
    try std.testing.expectEqual(baseline, countOpenFds());
}

test "integration: multi-descriptor receive wrapper closes descriptors" {
    const baseline = countOpenFds();
    var iteration: usize = 0;
    while (iteration < 32) : (iteration += 1) {
        var pair = try control.socketPair();
        defer pair[0].close();
        defer pair[1].close();

        const fd_a = try createTestFd("commz-multi-a");
        defer _ = std.c.close(fd_a);
        const fd_b = try createTestFd("commz-multi-b");
        defer _ = std.c.close(fd_b);

        try pair[0].sendFdOffers("multi", control.FdKind.generic, &.{ fd_a, fd_b });
        try std.testing.expectError(error.TooManyDescriptors, pair[1].receive());
    }
    try std.testing.expectEqual(baseline, countOpenFds());
}

test "integration: descriptor without record and record without descriptor are rejected" {
    const baseline = countOpenFds();
    {
        var pair = try control.socketPair();
        defer pair[0].close();
        defer pair[1].close();

        const fd = try createTestFd("commz-missing-record");
        defer _ = std.c.close(fd);

        var message = control.ControlMessage{};
        message.kind = @intFromEnum(control.Kind.heartbeat);
        message.fd_count = 0;
        @memcpy(message.name[0..2], "hm");
        try pair[0].send(message, fd); // smuggled descriptor, record claims none
        try std.testing.expectError(error.UnexpectedDescriptor, pair[1].receive());

        const offer = try control.ControlMessage.initOffer(
            "hm",
            1,
            try commz.abi.Layout.compute(1024, 8, 4, 1, 0, 0, 8, std.heap.page_size_min),
            1024,
            8,
            4,
            1,
        );
        try pair[0].send(offer, null); // claims a descriptor but sends none
        try std.testing.expectError(error.MissingDescriptor, pair[1].receive());
    }

    try std.testing.expectEqual(baseline, countOpenFds());
}

test "integration: forked client calls the parent RPC server" {
    const methods = [_]commz.rpc.service.Method{.{ .id = 1, .name = "echo" }};
    const descriptor = commz.rpc.service.Service{
        .name = "it-rpc",
        .interface_id = 1,
        .methods = &methods,
    };

    const Echo = struct {
        fn handle(
            ctx: ?*anyopaque,
            call: *commz.rpc.CallContext,
            request: []const u8,
            replies: *commz.rpc.ReplySink,
        ) !void {
            _ = ctx;
            _ = call;
            try replies.sendFinal(request);
        }
    };
    const handlers = [_]commz.rpc.HandlerEntry{.{ .method = methods[0], .handler = Echo.handle }};

    const server = try commz.rpc.Server.create(std.testing.allocator, descriptor, &handlers, null, .{
        .block_size = 512,
        .block_count = 16,
        .ring_capacity = 8,
    });
    defer server.deinit();

    var pair = try control.socketPair();
    const pid = std.c.fork();
    if (pid < 0) {
        pair[0].close();
        pair[1].close();
        return error.ForkFailed;
    }

    if (pid == 0) {
        pair[0].close();
        var client = commz.rpc.Client.attachFromOffers(
            std.heap.c_allocator,
            &pair[1],
            .{ .timeout_ns = 5_000_000_000 },
        ) catch std.c._exit(50);
        var out: [64]u8 = undefined;
        const result = client.call(1, "ping", &out, 5_000_000_000) catch std.c._exit(51);
        const ok = result.status == .ok and result.written == 4 and std.mem.eql(u8, out[0..4], "ping");
        client.deinit();
        pair[1].close();
        std.c._exit(if (ok) 0 else 52);
    }

    pair[1].close();
    defer pair[0].close();
    try server.offerTo(&pair[0]);
    _ = try server.serveOnce(5_000_000_000);
    try std.testing.expectEqual(@as(c_int, 0), waitFor(pid));
}

test "integration: DMA-BUF descriptor crosses SCM_RIGHTS into a child" {
    const dmabuf = commz.device.dmabuf;
    const page = std.heap.page_size_min;

    const memfd = if (builtin.os.tag == .linux)
        posix.memfd_create("commz-dmabuf-it", posix.MFD.CLOEXEC | posix.MFD.ALLOW_SEALING) catch
            return error.SkipZigTest
    else
        return error.SkipZigTest;
    defer _ = std.c.close(memfd);
    if (std.c.ftruncate(memfd, page) != 0) return error.SkipZigTest;
    dmabuf.sealForUdmaBuf(memfd) catch return error.SkipZigTest;
    const mem = posix.mmap(null, page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, memfd, 0) catch return error.SkipZigTest;
    defer posix.munmap(mem);
    mem[0] = 0xA5;

    var dma = dmabuf.DmaBuf.createFromMemfd(memfd, 0, page) catch |err| switch (err) {
        error.PermissionDenied, error.OpenFailed, error.IoctlFailed => return error.SkipZigTest,
        else => return err,
    };
    defer dma.deinit();

    var pair = try control.socketPair();
    const pid = std.c.fork();
    if (pid < 0) {
        pair[0].close();
        pair[1].close();
        return error.ForkFailed;
    }

    if (pid == 0) {
        pair[0].close();
        var offer = pair[1].receiveOffer() catch std.c._exit(60);
        var child_buffer = dmabuf.DmaBuf.fromFd(offer.fd, page) catch std.c._exit(61);
        offer.fd = -1;
        const ok = child_buffer.slice()[0] == 0xA5;
        child_buffer.deinit();
        pair[1].close();
        std.c._exit(if (ok) 0 else 62);
    }

    pair[1].close();
    defer pair[0].close();
    const layout = try commz.abi.Layout.compute(page, 1, 2, 1, 0, 0, 8, page);
    const message = try control.ControlMessage.initOffer("dmabuf", 1, layout, page, 1, 2, 1);
    try pair[0].sendOffer(message, dma.fd);
    try std.testing.expectEqual(@as(c_int, 0), waitFor(pid));
}

test "integration: event wake fd crosses UDS SCM_RIGHTS and wakes poll" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    const event_mod = commz.ipc.event;
    const event = try event_mod.Event.create(std.testing.allocator, "it-event-wake");
    defer event.deinit();

    var pair = try control.socketPair();
    const pid = std.c.fork();
    if (pid < 0) {
        pair[0].close();
        pair[1].close();
        return error.ForkFailed;
    }
    if (pid == 0) {
        pair[0].close();
        defer pair[1].close();
        var state_offer = pair[1].receiveFdOffer() catch std.c._exit(70);
        defer state_offer.close();
        var wake_set = pair[1].receiveFdOffers() catch std.c._exit(71);
        defer wake_set.close();
        const child_event = event_mod.Event.attachWithWake(
            std.heap.c_allocator,
            state_offer.fd,
            wake_set.fdSlice(),
        ) catch std.c._exit(72);
        state_offer.fd = -1;
        wake_set.fd_count = 0;
        defer child_event.deinit();
        commz.platform.sleepNanos(20 * std.time.ns_per_ms);
        var notifier = child_event.notifier();
        notifier.notify(11) catch std.c._exit(73);
        std.c._exit(0);
    }

    pair[1].close();
    defer pair[0].close();

    var wake_fds: [2]posix.fd_t = undefined;
    const wake_count = event.exportWakeFds(&wake_fds) orelse return error.MissingWakeFd;
    try pair[0].sendFdOffer("event/state", control.FdKind.generic, event.fd);
    try pair[0].sendFdOffers("event/wake", control.FdKind.eventfd, wake_fds[0..wake_count]);

    try std.testing.expect(event.wakeFd() != null);
    var set = event_mod.WaitSet{};
    try set.add(event.listener());
    const ready = try set.wait(1_000_000_000);
    try std.testing.expectEqual(@as(u64, 1), ready);
    try std.testing.expectEqual(@as(u64, 1 << 11), set.pending[0]);
    try std.testing.expectEqual(@as(c_int, 0), waitFor(pid));
}

test "integration: topic wake fd crosses UDS SCM_RIGHTS" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    var topic = try Topic.create(std.testing.allocator, .{
        .name = "it-topic-wake",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    var pair = try control.socketPair();
    const pid = std.c.fork();
    if (pid < 0) {
        pair[0].close();
        pair[1].close();
        return error.ForkFailed;
    }
    if (pid == 0) {
        pair[0].close();
        defer pair[1].close();
        var offer = pair[1].receiveOffer() catch std.c._exit(80);
        defer offer.close();
        var wake_set = pair[1].receiveFdOffers() catch std.c._exit(81);
        defer wake_set.close();
        const child_topic = Topic.attachWithWakeFds(
            std.heap.c_allocator,
            offer.fd,
            wake_set.fdSlice(),
            .{},
        ) catch std.c._exit(82);
        offer.fd = -1;
        wake_set.fd_count = 0;
        defer child_topic.deinit();
        var subscriber = child_topic.subscriber();
        commz.platform.sleepNanos(20 * std.time.ns_per_ms);
        var received = (subscriber.takeBlocking(1_000_000_000) catch std.c._exit(83)) orelse std.c._exit(84);
        const ok = received.payload.len == 5 and std.mem.eql(u8, received.payload, "wake!");
        received.release();
        std.c._exit(if (ok) 0 else 85);
    }

    pair[1].close();
    defer pair[0].close();

    var wake_fds: [2]posix.fd_t = undefined;
    const wake_count = topic.exportWakeFds(&wake_fds) orelse return error.MissingWakeFd;
    const offer = try offerFor(topic);
    try pair[0].sendOffer(offer, topic.segmentFd());
    try pair[0].sendFdOffers("topic/wake", control.FdKind.eventfd, wake_fds[0..wake_count]);
    commz.platform.sleepNanos(60 * std.time.ns_per_ms);
    var publisher = topic.publisher();
    try std.testing.expectEqual(commz.shm.PublishResult.published, try publisher.publishSlice("wake!"));
    try std.testing.expectEqual(@as(c_int, 0), waitFor(pid));
}

test "integration: four forked producers publish into one MPMC ring" {
    const producers = 4;
    const per_producer = 64;
    const total = producers * per_producer;

    var topic = try Topic.create(std.testing.allocator, .{
        .name = "it-mpmc",
        .block_size = 256,
        .block_count = 512,
        .ring_capacity = 512,
        .qos = .{ .overflow = .block, .history = .keep_all },
    });
    defer topic.deinit();

    var pids: [producers]std.c.pid_t = undefined;
    var pairs: [producers][2]control.Connection = undefined;

    for (0..producers) |producer| {
        pairs[producer] = try control.socketPair();
        const pid = std.c.fork();
        if (pid < 0) {
            pairs[producer][0].close();
            pairs[producer][1].close();
            return error.ForkFailed;
        }
        pids[producer] = pid;

        if (pid == 0) {
            pairs[producer][0].close();
            const offer = pairs[producer][1].receiveOffer() catch std.c._exit(40);
            var child_topic = Topic.attach(std.heap.c_allocator, offer.fd, .{ .overflow = .block, .history = .keep_all }) catch std.c._exit(41);
            var publisher = child_topic.publisher();
            var index: usize = 0;
            while (index < per_producer) : (index += 1) {
                var buffer: [64]u8 = undefined;
                const payload = std.fmt.bufPrint(buffer[0..], "p{d}-{d}", .{ producer, index }) catch std.c._exit(42);
                const result = publisher.publishSlice(payload) catch std.c._exit(43);
                if (result != .published) std.c._exit(44);
            }
            child_topic.deinit();
            pairs[producer][1].close();
            std.c._exit(0);
        }

        pairs[producer][1].close();
        const offer = try offerFor(topic);
        try pairs[producer][0].sendOffer(offer, topic.segmentFd());
        pairs[producer][0].close();
    }

    for (pids) |pid| {
        try std.testing.expectEqual(@as(c_int, 0), waitFor(pid));
    }

    var subscriber = topic.subscriber();
    var per_child: [producers]usize = [_]usize{0} ** producers;
    var taken: usize = 0;
    while (taken < total) : (taken += 1) {
        var received = (try subscriber.takeBlocking(5_000_000)) orelse return error.MissingSample;
        defer received.release();
        const payload = received.payload;
        try std.testing.expect(payload.len >= 4);
        try std.testing.expectEqual(@as(u8, 'p'), payload[0]);
        const child = payload[1] - '0';
        try std.testing.expect(child < producers);
        per_child[child] += 1;
    }
    for (per_child) |count| try std.testing.expectEqual(per_producer, count);
    try std.testing.expectEqual(@as(u64, 0), topic.stats().dropped_total);
}
