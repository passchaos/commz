//! RPC request/reply tests. Kept separate from `local.zig` so the
//! implementation file stays navigable.

const std = @import("std");
const builtin = @import("builtin");
const ipc = @import("ipc");
const discovery = @import("discovery");
const posix = std.posix;
const local = @import("local.zig");
const service_mod = @import("service.zig");
const wire = @import("wire.zig");
const control = ipc.ipc.control;
const topic_mod = ipc.shm.topic;
const broker_mod = discovery.broker;
const fs_registry = discovery.fs_registry;
const platform = ipc.platform;
const abi = ipc.abi;
const qos_mod = ipc.core.qos;
const Topic = topic_mod.Topic;
const Server = local.Server;
const Client = local.Client;
const HandlerEntry = local.HandlerEntry;
const CallContext = local.CallContext;
const ReplySink = local.ReplySink;
const CallView = local.CallView;
const RequestLoan = local.RequestLoan;
const CallResult = local.CallResult;

const test_methods = [_]service_mod.Method{
    .{ .id = 1, .name = "echo" },
    .{ .id = 2, .name = "slow" },
    .{ .id = 3, .name = "boom" },
    .{ .id = 4, .name = "stream" },
};

const test_service = service_mod.Service{
    .name = "test",
    .interface_id = 0xCAFE,
    .methods = &test_methods,
};

fn echoHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = call;
    try replies.sendFinal(request);
}

fn slowHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = call;
    _ = request;
    platform.sleepNanos(2_000_000);
    try replies.sendFinal("slow");
}

fn errorHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = call;
    _ = request;
    _ = replies;
    return error.Boom;
}

fn streamHandler(ctx: ?*anyopaque, call: *CallContext, request: []const u8, replies: *ReplySink) !void {
    _ = ctx;
    _ = call;
    _ = request;
    try replies.sendChunk("a");
    try replies.sendChunk("b");
    try replies.sendFinal("c");
}

const test_handlers = [_]HandlerEntry{
    .{ .method = test_methods[0], .handler = echoHandler },
    .{ .method = test_methods[1], .handler = slowHandler },
    .{ .method = test_methods[2], .handler = errorHandler },
    .{ .method = test_methods[3], .handler = streamHandler },
};

const TestPair = struct { server: *Server, client: *Client };

fn makePairWithClients(max_clients: u32) !TestPair {
    const server = try Server.create(
        std.testing.allocator,
        test_service,
        &test_handlers,
        null,
        .{
            .block_size = 512,
            .block_count = 32,
            .ring_capacity = 16,
            .max_clients = max_clients,
        },
    );
    errdefer server.deinit();
    const client = try Client.initFromServer(std.testing.allocator, server, .{ .timeout_ns = 1_000_000 });
    return .{ .server = server, .client = client };
}

fn makePair() !TestPair {
    return makePairWithClients(1);
}

test "rpc: unary echo call round trip" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(1, "ping");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    var out: [64]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.ok, result.status);
    try std.testing.expectEqual(@as(usize, 4), result.written);
    try std.testing.expectEqualStrings("ping", out[0..4]);
}

test "rpc: callView returns a zero-copy reply" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(1, "ping");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    var view = try pair.client.receiveReplyView(id, 1_000_000);
    defer view.release();
    try std.testing.expectEqual(wire.Status.ok, view.status);
    try std.testing.expectEqualStrings("ping", view.payload);
}

fn loanFinalHandler(
    ctx: ?*anyopaque,
    call: *CallContext,
    request: []const u8,
    replies: *ReplySink,
) !void {
    _ = ctx;
    _ = call;
    _ = request;
    const out = try replies.loanFinal(4);
    @memcpy(out, "loan");
}

test "rpc: loanFinal writes the reply directly into the loan" {
    const method = service_mod.Method{ .id = 1, .name = "loan" };
    const methods = [_]service_mod.Method{method};
    const service = service_mod.Service{
        .name = "rpc-loan-final",
        .interface_id = 2,
        .methods = &methods,
    };
    const handlers = [_]HandlerEntry{.{ .method = method, .handler = loanFinalHandler }};
    const server = try Server.create(std.testing.allocator, service, &handlers, null, .{
        .block_size = 512,
        .block_count = 4,
        .ring_capacity = 4,
    });
    defer server.deinit();
    const client = try Client.initFromServer(std.testing.allocator, server, .{ .timeout_ns = 1_000_000 });
    defer client.deinit();

    const id = try client.sendRequest(1, "x");
    try std.testing.expect(try server.serveOnce(1_000_000));
    var view = try client.receiveReplyView(id, 1_000_000);
    defer view.release();
    try std.testing.expectEqual(wire.Status.ok, view.status);
    try std.testing.expectEqualStrings("loan", view.payload);
}

test "rpc: loanRequest writes the payload in shared memory" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    var request = try pair.client.loanRequest(1, 4);
    @memcpy(request.payload()[0..4], "ping");
    const id = try request.send();
    try std.testing.expect(try pair.server.serveOnce(1_000_000));

    var view = try pair.client.receiveReplyView(id, 1_000_000);
    defer view.release();
    try std.testing.expectEqual(wire.Status.ok, view.status);
    try std.testing.expectEqualStrings("ping", view.payload);
}

test "rpc: method not found produces an error reply" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    var out: [64]u8 = undefined;
    const missing = try pair.client.sendRequest(99, "x");
    _ = try pair.server.serveOnce(1_000_000);
    const missing_result = try pair.client.receiveReply(missing, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.method_not_found, missing_result.status);
}

test "rpc: handler error is reported as handler_error" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(3, "x");
    _ = try pair.server.serveOnce(1_000_000);
    var out: [64]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.handler_error, result.status);
}

test "rpc: expired request is rejected by the server" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    pair.client.options.timeout_ns = 0;
    const id = try pair.client.sendRequest(1, "x");
    platform.sleepNanos(1_000);
    _ = try pair.server.serveOnce(1_000_000);
    var out: [64]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.deadline_exceeded, result.status);
}

test "rpc: client receive timeout returns DeadlineExceeded" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const request_id = try pair.client.sendRequest(1, "x");
    var out: [64]u8 = undefined;
    try std.testing.expectError(error.DeadlineExceeded, pair.client.receiveReply(request_id, &out, 1_000));
}

test "rpc: malformed Cap'n Proto payload is rejected" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    pair.client.options.codec = .capnp;
    const id = try pair.client.sendRequest(1, "not capnp");
    _ = try pair.server.serveOnce(1_000_000);
    var out: [64]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.codec_invalid, result.status);
}

test "rpc: oversized request is rejected before publish" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    var payload: [1024]u8 = [_]u8{0} ** 1024;
    try std.testing.expectError(error.RequestTooLarge, pair.client.sendRequest(1, &payload));
}

test "rpc: direct single-block topics serve sequential calls" {
    const server = try Server.create(
        std.testing.allocator,
        test_service,
        &test_handlers,
        null,
        .{
            .block_size = 512,
            .block_count = 1,
            .ring_capacity = 8,
            .spsc = true,
            .track_stats = false,
            .qos = .{ .history = .keep_all, .overflow = .block },
        },
    );
    defer server.deinit();
    const client = try Client.initFromServer(std.testing.allocator, server, .{ .timeout_ns = 1_000_000 });
    defer client.deinit();

    try std.testing.expect(server.request_topic.direct);
    try std.testing.expect(server.reply_topic.direct);

    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        var request = try client.loanRequest(1, 4);
        @memcpy(request.payload()[0..4], "ping");
        const id = try request.send();
        try std.testing.expect(try server.serveOnce(1_000_000));
        var view = try client.receiveReplyView(id, 1_000_000);
        try std.testing.expectEqual(wire.Status.ok, view.status);
        try std.testing.expectEqualStrings("ping", view.payload);
        view.release();
    }
}

test "rpc: direct topics release the request before the reply becomes visible" {
    const server = try Server.create(
        std.testing.allocator,
        test_service,
        &test_handlers,
        null,
        .{
            .block_size = 512,
            .block_count = 1,
            .ring_capacity = 8,
            .spsc = true,
            .track_stats = false,
            .qos = .{ .history = .keep_all, .overflow = .block },
        },
    );
    defer server.deinit();
    const client = try Client.initFromServer(std.testing.allocator, server, .{ .timeout_ns = 100_000_000 });
    defer client.deinit();

    const Context = struct {
        client: *Client,
        server: *Server,
        iterations: usize,

        fn run(ctx: *@This()) void {
            var i: usize = 0;
            while (i < ctx.iterations) : (i += 1) {
                if (!(ctx.server.serveOnce(100_000_000) catch return)) return;
            }
        }
    };

    var ctx = Context{ .client = client, .server = server, .iterations = 5000 };
    const thread = try std.Thread.spawn(.{}, Context.run, .{&ctx});
    defer thread.join();

    var i: usize = 0;
    while (i < ctx.iterations) : (i += 1) {
        var request = try client.loanRequest(1, 4);
        @memcpy(request.payload()[0..4], "ping");
        const id = try request.send();
        var view = try client.receiveReplyView(id, 100_000_000);
        try std.testing.expectEqual(wire.Status.ok, view.status);
        try std.testing.expectEqualStrings("ping", view.payload);
        view.release();
    }
}

test "rpc: fire-and-forget dispatches without a reply" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    try pair.client.sendRequestFireAndForget(1, "fire");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    try std.testing.expectEqual(@as(?topic_mod.Received, null), try pair.client.reply_sub.take());
}

test "rpc: streamed reply chunks are delivered in order" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(4, "x");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));

    var first = try pair.client.receiveReplyChunk(id, 1_000_000);
    try std.testing.expect(!first.is_final);
    try std.testing.expectEqualStrings("a", first.payload);
    first.release();

    var second = try pair.client.receiveReplyChunk(id, 1_000_000);
    try std.testing.expect(!second.is_final);
    try std.testing.expectEqualStrings("b", second.payload);
    second.release();

    var last = try pair.client.receiveReplyChunk(id, 1_000_000);
    try std.testing.expect(last.is_final);
    try std.testing.expectEqualStrings("c", last.payload);
    last.release();
}

test "rpc: streamed chunks concatenate through receiveReply" {
    var pair = try makePair();
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }

    const id = try pair.client.sendRequest(4, "x");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    var out: [8]u8 = undefined;
    const result = try pair.client.receiveReply(id, &out, 1_000_000);
    try std.testing.expectEqual(wire.Status.ok, result.status);
    try std.testing.expectEqual(@as(usize, 3), result.written);
    try std.testing.expectEqualStrings("abc", out[0..3]);
}

test "rpc: two clients share one server and filter replies by request id" {
    var pair = try makePairWithClients(2);
    defer {
        pair.client.deinit();
        pair.server.deinit();
    }
    const second = try Client.initFromServer(std.testing.allocator, pair.server, .{ .timeout_ns = 1_000_000 });
    defer second.deinit();

    const first_id = try pair.client.sendRequest(1, "one");
    const second_id = try second.sendRequest(1, "two");
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    try std.testing.expect(try pair.server.serveOnce(1_000_000));

    var out: [16]u8 = undefined;
    // Receive in the opposite order of the replies. With a shared single
    // reply ring the second client would consume and discard the first
    // client's reply; a fan-out reply topic delivers both to both clients.
    const other = try second.receiveReply(second_id, &out, 1_000_000);
    try std.testing.expectEqualStrings("two", out[0..other.written]);
    const first = try pair.client.receiveReply(first_id, &out, 1_000_000);
    try std.testing.expectEqualStrings("one", out[0..first.written]);
}

test "rpc: dynamic server open and multiple servers share a service" {
    var path_buffer: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buffer[0..], "/tmp/commz-rpc-dynamic-{d}.sock", .{std.c.getpid()});

    const broker = try broker_mod.Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();
    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        broker.run() catch std.c._exit(1);
        std.c._exit(0);
    }

    const config = service_mod.Config{
        .block_size = 512,
        .block_count = 32,
        .ring_capacity = 16,
        .qos = .{ .history = .keep_all, .overflow = .block },
        .spsc = false,
        .max_clients = 2,
        .track_stats = false,
        .spin_ns = 50_000,
    };
    {
        var first = try Server.create(std.testing.allocator, test_service, &test_handlers, null, config);
        defer first.deinit();
        try first.register(path);

        var second = try Server.open(std.testing.allocator, test_service, &test_handlers, null, config, path);
        defer second.deinit();

        var client_a = try Client.open(std.testing.allocator, test_service.name, path, .{ .timeout_ns = 1_000_000 });
        defer client_a.deinit();
        // The broker record carries the creator's QoS; the attached request
        // publisher must not fall back to keep_last/drop_oldest.
        try std.testing.expectEqual(qos_mod.History.keep_all, client_a.request_topic.qos.history);
        try std.testing.expectEqual(qos_mod.OverflowPolicy.block, client_a.request_topic.qos.overflow);
        var client_b = try Client.open(std.testing.allocator, test_service.name, path, .{ .timeout_ns = 1_000_000 });
        defer client_b.deinit();

        var out: [64]u8 = undefined;

        const id_a = try client_a.sendRequest(1, "one");
        try std.testing.expect(try first.serveOnce(1_000_000));
        const result_a = try client_a.receiveReply(id_a, &out, 1_000_000);
        try std.testing.expectEqualStrings("one", out[0..result_a.written]);

        const id_b = try client_b.sendRequest(1, "two");
        try std.testing.expect(try second.serveOnce(1_000_000));
        const result_b = try client_b.receiveReply(id_b, &out, 1_000_000);
        try std.testing.expectEqualStrings("two", out[0..result_b.written]);

        // Any server can serve any client.
        const id_c = try client_a.sendRequest(1, "three");
        try std.testing.expect(try second.serveOnce(1_000_000));
        const result_c = try client_a.receiveReply(id_c, &out, 1_000_000);
        try std.testing.expectEqualStrings("three", out[0..result_c.written]);

        first.heartbeat();
    }

    const list_client = broker_mod.Client.init(path);
    const entries = try list_client.list(std.testing.allocator);
    defer {
        for (entries) |entry| std.testing.allocator.free(entry.name);
        std.testing.allocator.free(entries);
    }
    try std.testing.expectEqual(@as(usize, 0), entries.len);
    try list_client.shutdown();
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "rpc: filesystem registry opens a service without a broker" {
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/commz-rpc-fs-{d}", .{std.c.getpid()});
    var root_z_buf: [128]u8 = undefined;
    const root_z = try std.fmt.bufPrintZ(&root_z_buf, "{s}", .{root});
    defer _ = std.c.rmdir(root_z.ptr);

    const config = service_mod.Config{
        .block_size = 512,
        .block_count = 32,
        .ring_capacity = 16,
        .qos = .{ .history = .keep_all, .overflow = .block },
        .spsc = false,
        .max_clients = 2,
        .track_stats = false,
        .spin_ns = 50_000,
    };

    {
        var first = try Server.createWithRegistry(std.testing.allocator, test_service, &test_handlers, null, config, root);
        defer first.deinit();
        var second = try Server.openWithRegistry(std.testing.allocator, test_service, &test_handlers, null, config, root);
        defer second.deinit();

        var client_a = try Client.openWithRegistry(std.testing.allocator, test_service.name, root, .{ .timeout_ns = 1_000_000 });
        defer client_a.deinit();
        var client_b = try Client.openWithRegistry(std.testing.allocator, test_service.name, root, .{ .timeout_ns = 1_000_000 });
        defer client_b.deinit();

        var out: [64]u8 = undefined;
        const id_a = try client_a.sendRequest(1, "one");
        try std.testing.expect(try first.serveOnce(1_000_000));
        const result_a = try client_a.receiveReply(id_a, &out, 1_000_000);
        try std.testing.expectEqualStrings("one", out[0..result_a.written]);

        const id_b = try client_b.sendRequest(1, "two");
        try std.testing.expect(try second.serveOnce(1_000_000));
        const result_b = try client_b.receiveReply(id_b, &out, 1_000_000);
        try std.testing.expectEqualStrings("two", out[0..result_b.written]);

        const id_c = try client_a.sendRequest(1, "three");
        try std.testing.expect(try second.serveOnce(1_000_000));
        const result_c = try client_a.receiveReply(id_c, &out, 1_000_000);
        try std.testing.expectEqualStrings("three", out[0..result_c.written]);
    }

    const registry = fs_registry.Registry.init(std.testing.allocator, root);
    try std.testing.expect((try registry.open("test/request")) == null);
}

test "rpc: a forked client opens a filesystem-registry service" {
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "/tmp/commz-rpc-fs-proc-{d}", .{std.c.getpid()});
    var root_z_buf: [128]u8 = undefined;
    const root_z = try std.fmt.bufPrintZ(&root_z_buf, "{s}", .{root});
    defer _ = std.c.rmdir(root_z.ptr);

    const config = service_mod.Config{
        .block_size = 512,
        .block_count = 32,
        .ring_capacity = 16,
        .qos = .{ .history = .keep_all, .overflow = .block },
        .spsc = true,
        .track_stats = false,
        .spin_ns = 50_000,
    };
    var server = try Server.createWithRegistry(std.testing.allocator, test_service, &test_handlers, null, config, root);
    defer server.deinit();

    var pipe_fds: [2]posix.fd_t = undefined;
    if (std.c.pipe(&pipe_fds) != 0) return error.PipeFailed;
    const pid = std.c.fork();
    if (pid < 0) {
        _ = std.c.close(pipe_fds[0]);
        _ = std.c.close(pipe_fds[1]);
        return error.ForkFailed;
    }
    if (pid == 0) {
        _ = std.c.close(pipe_fds[0]);
        var client = Client.openWithRegistry(std.testing.allocator, test_service.name, root, .{
            .timeout_ns = 1_000_000,
        }) catch std.c._exit(10);
        const ready = [_]u8{'r'};
        _ = std.c.write(pipe_fds[1], &ready, 1);
        var out: [16]u8 = undefined;
        const result = client.call(1, "ping", &out, 1_000_000) catch std.c._exit(11);
        if (result.status != .ok or !std.mem.eql(u8, out[0..result.written], "ping")) std.c._exit(12);
        const done = [_]u8{'d'};
        _ = std.c.write(pipe_fds[1], &done, 1);
        client.deinit();
        _ = std.c.close(pipe_fds[1]);
        std.c._exit(0);
    }

    _ = std.c.close(pipe_fds[1]);
    var byte: [1]u8 = undefined;
    if (std.c.read(pipe_fds[0], &byte, 1) != 1 or byte[0] != 'r') {
        _ = std.c.close(pipe_fds[0]);
        return error.ChildFailed;
    }
    try std.testing.expect(try server.serveOnce(1_000_000));
    if (std.c.read(pipe_fds[0], &byte, 1) != 1 or byte[0] != 'd') {
        _ = std.c.close(pipe_fds[0]);
        return error.ChildFailed;
    }
    _ = std.c.close(pipe_fds[0]);
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 0), status);
}

test "rpc: single in-flight request and loan discard preserve the next call" {
    var pair = try makePair();
    defer pair.server.deinit();
    defer pair.client.deinit();
    var loan = try pair.client.loanRequest(1, 4);
    try std.testing.expectError(error.RequestInFlight, pair.client.sendRequest(1, "second"));
    loan.discard();
    loan.discard();

    const id = try pair.client.sendRequest(1, "first");
    try std.testing.expectError(error.RequestInFlight, pair.client.loanRequest(1, 4));
    try std.testing.expectError(error.InvalidRequest, pair.client.receiveReplyView(id +% 1, 1_000_000));
    try std.testing.expect(try pair.server.serveOnce(1_000_000));
    var reply = try pair.client.receiveReplyView(id, 1_000_000);
    defer reply.release();
    try std.testing.expectEqualStrings("first", reply.payload);

    const next_id = try pair.client.sendRequest(1, "next");
    try std.testing.expectError(error.DeadlineExceeded, pair.client.receiveReplyView(next_id, 0));
    _ = try pair.client.sendRequest(1, "after timeout");
}
