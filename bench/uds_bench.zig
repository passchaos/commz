//! UDS control-plane benchmark.
//!
//! Measures the three control-plane shapes used by commz:
//! - a persistent socket-pair ping-pong (`pair`, `pair-fd`),
//! - a one-shot UDS connect/accept/reply cycle (`connect`),
//! - discovery-broker requests through the UDS broker (`broker-heartbeat`,
//!   `broker-lookup`).
//!
//! Run with:
//!   zig build uds-bench -- --iterations 100000
//!   zig build uds-bench -- --mode pair-fd --iterations 100000

const std = @import("std");
const builtin = @import("builtin");
const commz = @import("commz");
const platform = commz.platform;
const control = commz.ipc.control;

const percentile = @import("latency.zig").percentile;

var cpu_base: u32 = 2;

fn pinToCpu(cpu: u32) void {
    if (builtin.os.tag != .linux) return;
    var set: std.os.linux.cpu_set_t = [_]usize{0} ** (std.os.linux.CPU_SETSIZE / @sizeOf(usize));
    const bits = @bitSizeOf(usize);
    const word = cpu / bits;
    if (word >= set.len) std.debug.panic("benchmark CPU {d} exceeds affinity mask", .{cpu});
    set[word] = @as(usize, 1) << @intCast(cpu % bits);
    std.os.linux.sched_setaffinity(0, &set) catch |err|
        std.debug.panic("cannot pin benchmark worker to CPU {d}: {s}", .{ cpu, @errorName(err) });
}

fn waitReady(ready: *std.atomic.Value(u32)) void {
    _ = ready.fetchAdd(1, .acq_rel);
    while (ready.load(.acquire) < 2) std.atomic.spinLoopHint();
}

fn report(name: []const u8, latencies: []u64) void {
    std.mem.sort(u64, latencies, {}, std.sort.asc(u64));
    var total: u128 = 0;
    for (latencies) |latency| total += latency;
    const average: u64 = @intCast(total / latencies.len);
    const ops = if (average == 0)
        0
    else
        1_000_000_000.0 / @as(f64, @floatFromInt(average));
    std.debug.print(
        "uds {s:<16} iterations={d:>9} avg={d:>7}ns p50={d:>7}ns p99={d:>7}ns p999={d:>8}ns min={d:>6}ns max={d:>8}ns ops/s={d:>8.3}K\n",
        .{
            name,
            latencies.len,
            average,
            percentile(latencies, 500),
            percentile(latencies, 990),
            percentile(latencies, 999),
            latencies[0],
            latencies[latencies.len - 1],
            ops / 1_000.0,
        },
    );
}

fn makeHeartbeat() control.ControlMessage {
    var message = control.ControlMessage.initControl(.heartbeat);
    @memcpy(message.name[0..9], "uds-bench");
    return message;
}

const PairContext = struct {
    client: *control.Connection,
    server: *control.Connection,
    iterations: usize,
    warmup: usize,
    with_fd: bool,
    fd: std.posix.fd_t,
    latencies: []u64,
    ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
};

fn pairResponder(ctx: *PairContext) void {
    pinToCpu(cpu_base + 2);
    waitReady(&ctx.ready);
    const total = ctx.warmup + ctx.iterations;
    var i: usize = 0;
    if (ctx.with_fd) {
        while (i < total) : (i += 1) {
            var offer = ctx.server.receiveFdOffer() catch @panic("pair-fd receive failed");
            defer offer.close();
            ctx.server.sendFdOffer(offer.name(), offer.fdKind(), ctx.fd) catch @panic("pair-fd send failed");
        }
        return;
    }
    while (i < total) : (i += 1) {
        const result = ctx.server.receive() catch @panic("pair receive failed");
        if (result.fd) |fd| _ = std.c.close(fd);
        ctx.server.send(result.message, null) catch @panic("pair send failed");
    }
}

fn pairRequester(ctx: *PairContext) void {
    pinToCpu(cpu_base);
    waitReady(&ctx.ready);
    const total = ctx.warmup + ctx.iterations;
    var i: usize = 0;
    if (ctx.with_fd) {
        while (i < total) : (i += 1) {
            const start = platform.monotonicNanos();
            ctx.client.sendFdOffer("uds/bench", control.FdKind.generic, ctx.fd) catch @panic("pair-fd send failed");
            var offer = ctx.client.receiveFdOffer() catch @panic("pair-fd receive failed");
            offer.close();
            if (i >= ctx.warmup) ctx.latencies[i - ctx.warmup] = platform.monotonicNanos() - start;
        }
        return;
    }
    const message = makeHeartbeat();
    while (i < total) : (i += 1) {
        const start = platform.monotonicNanos();
        ctx.client.send(message, null) catch @panic("pair send failed");
        const result = ctx.client.receive() catch @panic("pair receive failed");
        if (result.fd) |fd| _ = std.c.close(fd);
        if (i >= ctx.warmup) ctx.latencies[i - ctx.warmup] = platform.monotonicNanos() - start;
    }
}

fn runPair(allocator: std.mem.Allocator, iterations: usize, warmup: usize, with_fd: bool) !void {
    var pair = try control.socketPair();
    defer {
        pair[0].close();
        pair[1].close();
    }
    var fd: std.posix.fd_t = -1;
    defer {
        if (fd >= 0) _ = std.c.close(fd);
    }
    if (with_fd) {
        fd = try std.posix.memfd_create("commz-uds-bench", std.posix.MFD.CLOEXEC);
    }

    const latencies = try allocator.alloc(u64, iterations);
    defer allocator.free(latencies);
    var ctx = PairContext{
        .client = &pair[0],
        .server = &pair[1],
        .iterations = iterations,
        .warmup = warmup,
        .with_fd = with_fd,
        .fd = fd,
        .latencies = latencies,
    };
    const responder = try std.Thread.spawn(.{}, pairResponder, .{&ctx});
    const requester = try std.Thread.spawn(.{}, pairRequester, .{&ctx});
    requester.join();
    responder.join();
    report(if (with_fd) "pair-fd" else "pair", latencies);
}

const ConnectContext = struct {
    server: *control.Server,
    iterations: usize,
    warmup: usize,
    ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
};

fn connectServer(ctx: *ConnectContext) void {
    pinToCpu(cpu_base + 2);
    waitReady(&ctx.ready);
    const total = ctx.warmup + ctx.iterations;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        var connection = ctx.server.accept() catch @panic("accept failed");
        defer connection.close();
        const result = connection.receive() catch @panic("connect receive failed");
        if (result.fd) |fd| _ = std.c.close(fd);
        connection.send(result.message, null) catch @panic("connect send failed");
    }
}

fn runConnect(allocator: std.mem.Allocator, iterations: usize, warmup: usize) !void {
    var path_buf: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buf[0..], "/tmp/commz-uds-bench-{d}.sock", .{std.c.getpid()});
    var server = try control.Server.init(path);
    defer server.deinit();

    const latencies = try allocator.alloc(u64, iterations);
    defer allocator.free(latencies);
    var ctx = ConnectContext{ .server = &server, .iterations = iterations, .warmup = warmup };
    const thread = try std.Thread.spawn(.{}, connectServer, .{&ctx});
    waitReady(&ctx.ready);

    const message = makeHeartbeat();
    const total = warmup + iterations;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const start = platform.monotonicNanos();
        var connection = control.connect(path) catch @panic("connect failed");
        connection.send(message, null) catch @panic("connect send failed");
        const result = connection.receive() catch @panic("connect receive failed");
        if (result.fd) |fd| _ = std.c.close(fd);
        connection.close();
        if (i >= warmup) latencies[i - warmup] = platform.monotonicNanos() - start;
    }
    thread.join();
    report("connect", latencies);
}

fn runBroker(allocator: std.mem.Allocator, iterations: usize, warmup: usize, lookup: bool) !void {
    var path_buf: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buf[0..], "/tmp/commz-uds-broker-{d}.sock", .{std.c.getpid()});
    const broker = try commz.discovery.Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();

    var topic = try commz.shm.Topic.create(allocator, .{
        .name = "uds-bench",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        broker.run() catch std.c._exit(1);
        std.c._exit(0);
    }

    const client = commz.discovery.BrokerClient.init(path);
    try client.registerTopic(topic);
    const latencies = try allocator.alloc(u64, iterations);
    defer allocator.free(latencies);
    const total = warmup + iterations;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const start = platform.monotonicNanos();
        if (lookup) {
            var offer = (try client.lookup("uds-bench")) orelse return error.MissingTopic;
            offer.close();
        } else {
            if (!try client.heartbeat("uds-bench")) return error.MissingTopic;
        }
        if (i >= warmup) latencies[i - warmup] = platform.monotonicNanos() - start;
    }
    _ = try client.unregister("uds-bench");
    try client.shutdown();
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    if (status != 0) return error.ChildFailed;
    report(if (lookup) "broker-lookup" else "broker-heartbeat", latencies);
}

fn runBrokerSession(allocator: std.mem.Allocator, iterations: usize, warmup: usize, lookup: bool) !void {
    var path_buf: [108]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buf[0..], "/tmp/commz-uds-session-{d}.sock", .{std.c.getpid()});
    const broker = try commz.discovery.Broker.init(std.heap.c_allocator, path);
    defer broker.deinit();

    var topic = try commz.shm.Topic.create(allocator, .{
        .name = "uds-bench",
        .block_size = 256,
        .block_count = 8,
        .ring_capacity = 4,
    });
    defer topic.deinit();

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        broker.run() catch std.c._exit(1);
        std.c._exit(0);
    }

    var session = try commz.discovery.BrokerSession.connect(path);
    defer session.deinit();
    try session.registerTopic(topic);
    const latencies = try allocator.alloc(u64, iterations);
    defer allocator.free(latencies);
    const total = warmup + iterations;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const start = platform.monotonicNanos();
        if (lookup) {
            var offer = (try session.lookup("uds-bench")) orelse return error.MissingTopic;
            offer.close();
        } else {
            if (!try session.heartbeat("uds-bench")) return error.MissingTopic;
        }
        if (i >= warmup) latencies[i - warmup] = platform.monotonicNanos() - start;
    }
    _ = try session.unregister("uds-bench");
    try session.shutdown();
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    if (status != 0) return error.ChildFailed;
    report(if (lookup) "session-lookup" else "session-heartbeat", latencies);
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;
    var mode: []const u8 = "all";
    var iterations: usize = 100_000;
    var warmup: usize = 1_000;

    var arg_it = try std.process.Args.Iterator.initAllocator(init.args, allocator);
    defer arg_it.deinit();
    _ = arg_it.next();
    while (arg_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--mode")) {
            mode = arg_it.next() orelse return error.MissingValue;
        } else if (std.mem.eql(u8, arg, "--iterations")) {
            const value = arg_it.next() orelse return error.MissingValue;
            iterations = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--warmup")) {
            const value = arg_it.next() orelse return error.MissingValue;
            warmup = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--cpu-base")) {
            const value = arg_it.next() orelse return error.MissingValue;
            cpu_base = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            std.debug.print(
                "usage: commz-uds-bench [--mode all|pair|pair-fd|connect|broker-heartbeat|broker-lookup|broker-session-heartbeat|broker-session-lookup] [--iterations N] [--warmup N] [--cpu-base N]\n",
                .{},
            );
            return;
        } else {
            return error.UnknownArgument;
        }
    }

    std.debug.print("commz UDS control-plane benchmark (CPUs {d}/{d})\n", .{ cpu_base, cpu_base + 2 });
    if (std.mem.eql(u8, mode, "all")) {
        try runPair(allocator, iterations, warmup, false);
        try runPair(allocator, iterations, warmup, true);
        try runConnect(allocator, iterations / 4, warmup / 4 + 1);
        try runBroker(allocator, iterations / 4, warmup / 4 + 1, false);
        try runBroker(allocator, iterations / 4, warmup / 4 + 1, true);
        try runBrokerSession(allocator, iterations / 4, warmup / 4 + 1, false);
        try runBrokerSession(allocator, iterations / 4, warmup / 4 + 1, true);
    } else if (std.mem.eql(u8, mode, "pair")) {
        try runPair(allocator, iterations, warmup, false);
    } else if (std.mem.eql(u8, mode, "pair-fd")) {
        try runPair(allocator, iterations, warmup, true);
    } else if (std.mem.eql(u8, mode, "connect")) {
        try runConnect(allocator, iterations, warmup);
    } else if (std.mem.eql(u8, mode, "broker-heartbeat")) {
        try runBroker(allocator, iterations, warmup, false);
    } else if (std.mem.eql(u8, mode, "broker-lookup")) {
        try runBroker(allocator, iterations, warmup, true);
    } else if (std.mem.eql(u8, mode, "broker-session-heartbeat")) {
        try runBrokerSession(allocator, iterations, warmup, false);
    } else if (std.mem.eql(u8, mode, "broker-session-lookup")) {
        try runBrokerSession(allocator, iterations, warmup, true);
    } else {
        return error.UnknownMode;
    }
}
