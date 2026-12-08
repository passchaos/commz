//! Local IPC ping-pong benchmark.
//!
//! Two threads exchange samples over two commz topics. The default path uses
//! `takeSpinBlocking`, so an active peer keeps the hot path syscall-free; the
//! waiter counters in shared memory let publishers skip wake syscalls when no
//! subscriber is blocked.
//!
//! Run with:
//!   zig build bench -Doptimize=ReleaseFast
//!
//! For a fair comparison with iceoryx2, pin the two threads to distinct
//! physical cores. The benchmark uses CPUs 2 and 4 by default.

const std = @import("std");
const commz = @import("commz");
const platform = commz.platform;

/// Base CPU for the requester/producer. The responder/consumer uses
/// `cpu_base + 2`, and MPMC workers use `cpu_base + index * 2`.
var cpu_base: u32 = 2;
/// Use exact 64-byte-aligned block sizes instead of power-of-two sizes. The
/// arena's reciprocal index makes non-power-of-two validation division-free.
var exact_blocks = false;

const Case = struct {
    payload_size: usize,
    iterations: usize,
    warmup: usize,
};

const cases = [_]Case{
    .{ .payload_size = 1, .iterations = 2_000_000, .warmup = 10_000 },
    .{ .payload_size = 64, .iterations = 2_000_000, .warmup = 10_000 },
    .{ .payload_size = 4096, .iterations = 500_000, .warmup = 5_000 },
    .{ .payload_size = 1024 * 1024, .iterations = 50_000, .warmup = 1_000 },
};

const Context = struct {
    request_topic: *commz.shm.Topic,
    reply_topic: *commz.shm.Topic,
    payload_size: usize,
    iterations: usize,
    warmup: usize,
    spin_ns: u64,
    timeout_ns: u64,
    inline_limit: u16,
    latencies: []u64,
    total_timing: bool = false,
    total_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
};

fn pinToCpu(cpu: u32) void {
    if (@import("builtin").os.tag != .linux) return;
    var set: std.os.linux.cpu_set_t = [_]usize{0} ** (std.os.linux.CPU_SETSIZE / @sizeOf(usize));
    const bits = @bitSizeOf(usize);
    const word = cpu / bits;
    if (word >= set.len) std.debug.panic("benchmark CPU {d} exceeds affinity mask", .{cpu});
    set[word] = @as(usize, 1) << @intCast(cpu % bits);
    std.os.linux.sched_setaffinity(0, &set) catch |err|
        std.debug.panic("cannot pin benchmark worker to CPU {d}: {s}", .{ cpu, @errorName(err) });
}

fn waitForStart(ctx: *Context) void {
    waitOnReady(&ctx.ready);
}

fn publishPayload(publisher: *commz.shm.Publisher, payload: []const u8, length: usize, use_inline: bool) void {
    if (use_inline) {
        while (true) {
            const result = publisher.publishSlice(payload[0..length]) catch @panic("inline publish failed");
            switch (result) {
                .published => return,
                .would_block => std.atomic.spinLoopHint(),
                else => @panic("inline publish dropped"),
            }
        }
    }

    var loan: commz.shm.Loan = undefined;
    while (true) {
        loan = publisher.loan() catch |err| switch (err) {
            error.Exhausted => {
                std.atomic.spinLoopHint();
                continue;
            },
            else => @panic("block loan failed"),
        };
        break;
    }
    loan.setLength(@intCast(length)) catch @panic("block setLength failed");
    while (true) {
        const result = publisher.publish(&loan) catch @panic("block publish failed");
        switch (result) {
            .published => return,
            .would_block => std.atomic.spinLoopHint(),
            else => @panic("block publish dropped"),
        }
    }
}

fn responder(ctx: *Context) void {
    pinToCpu(cpu_base + 2);
    var subscriber = ctx.request_topic.subscriber();
    var publisher = ctx.reply_topic.publisher();
    var zero: [commz.abi.inline_payload_capacity]u8 = [_]u8{0} ** commz.abi.inline_payload_capacity;
    waitForStart(ctx);

    var i: usize = 0;
    while (i < ctx.warmup + ctx.iterations) : (i += 1) {
        var received = (subscriber.takeSpinBlocking(ctx.timeout_ns, ctx.spin_ns) catch
            @panic("responder take failed")) orelse @panic("responder timeout");
        const length = received.payload.len;
        received.release();

        publishPayload(&publisher, zero[0..], length, length <= ctx.inline_limit);
    }
}

fn requester(ctx: *Context) void {
    pinToCpu(cpu_base);
    var publisher = ctx.request_topic.publisher();
    var subscriber = ctx.reply_topic.subscriber();
    var zero: [commz.abi.inline_payload_capacity]u8 = [_]u8{0} ** commz.abi.inline_payload_capacity;
    const use_inline = ctx.payload_size <= ctx.inline_limit;
    waitForStart(ctx);

    const total = ctx.warmup + ctx.iterations;
    var i: usize = 0;
    var loop_start: u64 = 0;
    while (i < total) : (i += 1) {
        const start = if (ctx.total_timing) 0 else platform.monotonicNanos();
        if (ctx.total_timing and i == ctx.warmup) loop_start = platform.monotonicNanos();
        publishPayload(&publisher, zero[0..], ctx.payload_size, use_inline);

        var received = (subscriber.takeSpinBlocking(ctx.timeout_ns, ctx.spin_ns) catch
            @panic("requester take failed")) orelse @panic("requester timeout");
        received.release();

        if (!ctx.total_timing and i >= ctx.warmup) {
            ctx.latencies[i - ctx.warmup] = platform.monotonicNanos() - start;
        }
    }
    if (ctx.total_timing) {
        ctx.total_ns.store(platform.monotonicNanos() - loop_start, .release);
    }
}

fn percentile(sorted: []const u64, p: usize) u64 {
    if (sorted.len == 0) return 0;
    const index = @min((sorted.len * p) / 100, sorted.len - 1);
    return sorted[index];
}

fn nextPowerOfTwo(value: u64) u64 {
    var result: u64 = 1;
    while (result < value) result <<= 1;
    return result;
}

fn benchBlockSize(payload_size: usize) u64 {
    const raw = commz.abi.block_header_bytes + payload_size;
    return if (exact_blocks) std.mem.alignForward(u64, raw, 64) else nextPowerOfTwo(raw);
}

fn runCase(
    allocator: std.mem.Allocator,
    case: Case,
    spin_ns: u64,
    inline_limit: u16,
    blocks: u64,
    ring_capacity: u64,
    track_stats: bool,
    trusted_local: bool,
    total_timing: bool,
) !void {
    // Power-of-two block sizes let the arena validate offsets with a mask;
    // exact 64-byte-aligned blocks halve memory for large payloads and the
    // reciprocal index keeps them division-free.
    const block_size = benchBlockSize(case.payload_size);
    // Inline storage is only reachable for payloads within the inline limit.
    // Disabling it for larger payloads lets single-block topics use the direct
    // handoff path instead of the ring.
    const effective_inline: u16 = if (case.payload_size <= inline_limit) inline_limit else 0;
    const qos: commz.Qos = .{
        .history = .keep_all,
        .overflow = .block,
        .reliability = .reliable,
        // Manual liveliness keeps publish free of clock_gettime and
        // last_publish/liveliness stores in the benchmark hot path.
        .liveliness = .manual_by_node,
    };

    const request_topic = try commz.shm.Topic.create(allocator, .{
        .name = "bench/request",
        .block_size = block_size,
        .block_count = blocks,
        .ring_capacity = ring_capacity,
        .qos = qos,
        .spsc = true,
        .track_stats = track_stats,
        .inline_max_bytes = effective_inline,
        .prefault = case.payload_size >= 64 * 1024,
        .lock_memory = case.payload_size >= 64 * 1024,
        .trusted_local = trusted_local,
    });
    defer request_topic.deinit();

    const reply_topic = try commz.shm.Topic.create(allocator, .{
        .name = "bench/reply",
        .block_size = block_size,
        .block_count = blocks,
        .ring_capacity = ring_capacity,
        .qos = qos,
        .spsc = true,
        .track_stats = track_stats,
        .inline_max_bytes = effective_inline,
        .prefault = case.payload_size >= 64 * 1024,
        .lock_memory = case.payload_size >= 64 * 1024,
        .trusted_local = trusted_local,
    });
    defer reply_topic.deinit();

    const latencies = try allocator.alloc(u64, case.iterations);
    defer allocator.free(latencies);

    var ctx = Context{
        .request_topic = request_topic,
        .reply_topic = reply_topic,
        .payload_size = case.payload_size,
        .iterations = case.iterations,
        .warmup = case.warmup,
        .spin_ns = spin_ns,
        .timeout_ns = 5_000_000_000,
        .inline_limit = inline_limit,
        .latencies = latencies,
        .total_timing = total_timing,
    };

    const responder_thread = try std.Thread.spawn(.{}, responder, .{&ctx});
    const requester_thread = try std.Thread.spawn(.{}, requester, .{&ctx});
    requester_thread.join();
    responder_thread.join();

    var average: u64 = 0;
    if (total_timing) {
        average = ctx.total_ns.load(.acquire) / case.iterations;
    } else {
        std.mem.sort(u64, latencies, {}, std.sort.asc(u64));
        var total_ns: u128 = 0;
        for (latencies) |latency| total_ns += latency;
        average = @intCast(total_ns / latencies.len);
    }
    const throughput_m = 1_000.0 / @as(f64, @floatFromInt(average));

    std.debug.print(
        "payload={d:>7}B iterations={d:>9} avg={d:>6}ns p50={d:>6}ns p99={d:>6}ns p999={d:>7}ns min={d:>5}ns max={d:>7}ns oneway_avg={d:>6}ns oneway_p50={d:>6}ns oneway_p99={d:>6}ns throughput={d:>7.3} Mroundtrips/s\n",
        .{
            case.payload_size,
            case.iterations,
            average,
            if (total_timing) 0 else percentile(latencies, 50),
            if (total_timing) 0 else percentile(latencies, 99),
            if (total_timing) 0 else percentile(latencies, 999),
            if (total_timing) 0 else latencies[0],
            if (total_timing) 0 else latencies[latencies.len - 1],
            average / 2,
            if (total_timing) 0 else percentile(latencies, 50) / 2,
            if (total_timing) 0 else percentile(latencies, 99) / 2,
            throughput_m,
        },
    );
}

const ThroughputContext = struct {
    topic: *commz.shm.Topic,
    payload_size: usize,
    iterations: usize,
    spin_ns: u64,
    timeout_ns: u64,
    inline_limit: u16,
    batch_size: usize,
    ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    elapsed_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    consumed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

fn waitOnReady(ready: *std.atomic.Value(u32)) void {
    _ = ready.fetchAdd(1, .acq_rel);
    while (ready.load(.acquire) < 2) std.atomic.spinLoopHint();
}

fn effectiveBatchSize(payload_size: usize, override: usize) usize {
    if (override > 0) return @min(override, 128);
    // The per-batch cost is dominated by cross-core transfers of the free-list
    // and ring indices, so larger batches amortize it. 64 wins for the
    // 1024-block small-payload ring; the 256-block 1 MiB ring prefers 32,
    // which keeps more blocks in flight without growing the in-flight set.
    return if (payload_size <= 64 * 1024) 64 else 32;
}

fn throughputProducer(ctx: *ThroughputContext) void {
    pinToCpu(cpu_base);
    var publisher = ctx.topic.publisher();
    var zero: [commz.abi.inline_payload_capacity]u8 = [_]u8{0} ** commz.abi.inline_payload_capacity;
    const use_inline = ctx.payload_size <= ctx.inline_limit;
    const use_batch_publish = !use_inline;
    const batch_size = ctx.batch_size;
    var loans: [128]commz.shm.Loan = undefined;
    var inline_slices: [128][]const u8 = undefined;
    for (&inline_slices) |*slice| slice.* = zero[0..ctx.payload_size];
    waitOnReady(&ctx.ready);

    var produced: usize = 0;
    while (produced < ctx.iterations) {
        if (!use_batch_publish) {
            const want = @min(batch_size, ctx.iterations - produced);
            const pushed = publisher.publishSliceBatch(inline_slices[0..want]) catch
                @panic("inline batch publish failed");
            if (pushed == 0) {
                std.atomic.spinLoopHint();
                continue;
            }
            produced += pushed;
            continue;
        }

        const want = @min(batch_size, ctx.iterations - produced);
        const count = publisher.loanBatchSized(loans[0..want], ctx.payload_size) catch
            @panic("throughput loanBatchSized failed");
        if (count == 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        const pushed = publisher.publishBatchTrusted(loans[0..count]) catch @panic("throughput publishBatch failed");
        produced += pushed;
        if (pushed < count) {
            for (loans[pushed..count]) |*loan| publisher.cancel(loan);
        }
    }
}

fn throughputConsumer(ctx: *ThroughputContext) void {
    pinToCpu(cpu_base + 2);
    var subscriber = ctx.topic.subscriber();
    waitOnReady(&ctx.ready);

    const start = platform.monotonicNanos();
    const batch_size = ctx.batch_size;
    var consumed: usize = 0;
    var batch: [128]commz.shm.Received = undefined;
    while (consumed < ctx.iterations) {
        var count = subscriber.takeBatch(batch[0..batch_size]) catch |err| {
            std.debug.print("takeBatch error: {s}\n", .{@errorName(err)});
            @panic("throughput take failed");
        };
        if (count == 0) {
            const maybe = subscriber.takeSpinBlocking(ctx.timeout_ns, ctx.spin_ns) catch
                @panic("throughput take failed");
            if (maybe) |received| {
                batch[0] = received;
                count = 1;
            } else {
                @panic("throughput timeout");
            }
        }
        commz.shm.Received.releaseBatch(batch[0..count]);
        consumed += count;
    }
    ctx.elapsed_ns.store(platform.monotonicNanos() - start, .release);
    ctx.consumed.store(consumed, .release);
}

fn runThroughput(
    allocator: std.mem.Allocator,
    payload_size: usize,
    iterations: usize,
    spin_ns: u64,
    inline_limit: u16,
    batch_override: usize,
) !void {
    const block_size = benchBlockSize(payload_size);
    const block_count: u64 = if (payload_size <= 64 * 1024) 1024 else 256;
    // Inline storage is unreachable for payloads above the limit; leaving it
    // disabled lets the topic take the block-only ring paths.
    const effective_inline: u16 = if (payload_size <= inline_limit) inline_limit else 0;
    const qos: commz.Qos = .{
        .history = .keep_all,
        .overflow = .block,
        .reliability = .reliable,
        .liveliness = .manual_by_node,
    };

    const topic = try commz.shm.Topic.create(allocator, .{
        .name = "bench/throughput",
        .block_size = block_size,
        .block_count = block_count,
        .ring_capacity = block_count,
        .qos = qos,
        .spsc = true,
        .track_stats = false,
        .inline_max_bytes = effective_inline,
        .prefault = payload_size >= 64 * 1024,
        .lock_memory = payload_size >= 64 * 1024,
    });
    defer topic.deinit();

    var ctx = ThroughputContext{
        .topic = topic,
        .payload_size = payload_size,
        .iterations = iterations,
        .spin_ns = spin_ns,
        .timeout_ns = 5_000_000_000,
        .inline_limit = inline_limit,
        .batch_size = effectiveBatchSize(payload_size, batch_override),
    };

    const consumer_thread = try std.Thread.spawn(.{}, throughputConsumer, .{&ctx});
    const producer_thread = try std.Thread.spawn(.{}, throughputProducer, .{&ctx});
    producer_thread.join();
    consumer_thread.join();

    const elapsed_ns = ctx.elapsed_ns.load(.acquire);
    const messages_per_second = if (elapsed_ns == 0)
        0
    else
        @as(f64, @floatFromInt(iterations)) * 1_000_000_000.0 / @as(f64, @floatFromInt(elapsed_ns));
    const megabytes_per_second = messages_per_second * @as(f64, @floatFromInt(payload_size)) / (1024.0 * 1024.0);

    std.debug.print(
        "throughput payload={d:>7}B iterations={d:>9} elapsed={d:>9.3}ms msgs/s={d:>8.3}M MB/s={d:>8.3}\n",
        .{
            payload_size,
            iterations,
            @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0,
            messages_per_second / 1_000_000.0,
            megabytes_per_second,
        },
    );
}

fn sendTopicOffer(connection: *commz.ipc.control.Connection, topic: *commz.shm.Topic) !void {
    const header = topic.header;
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
    var message = try commz.ipc.control.ControlMessage.initOffer(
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
    try connection.sendOffer(message, topic.segmentFd());
}

fn runMultiProcess(
    allocator: std.mem.Allocator,
    case: Case,
    spin_ns: u64,
    inline_limit: u16,
    blocks: u64,
    ring_capacity: u64,
    total_timing: bool,
) !void {
    const block_size = benchBlockSize(case.payload_size);
    const effective_inline: u16 = if (case.payload_size <= inline_limit) inline_limit else 0;
    const qos: commz.Qos = .{
        .history = .keep_all,
        .overflow = .block,
        .reliability = .reliable,
        .liveliness = .manual_by_node,
    };

    const request_topic = try commz.shm.Topic.create(allocator, .{
        .name = "bench/mp/request",
        .block_size = block_size,
        .block_count = blocks,
        .ring_capacity = ring_capacity,
        .qos = qos,
        .spsc = true,
        .track_stats = false,
        .inline_max_bytes = effective_inline,
        .prefault = case.payload_size >= 64 * 1024,
        .lock_memory = case.payload_size >= 64 * 1024,
    });
    defer request_topic.deinit();

    const reply_topic = try commz.shm.Topic.create(allocator, .{
        .name = "bench/mp/reply",
        .block_size = block_size,
        .block_count = blocks,
        .ring_capacity = ring_capacity,
        .qos = qos,
        .spsc = true,
        .track_stats = false,
        .inline_max_bytes = effective_inline,
        .prefault = case.payload_size >= 64 * 1024,
        .lock_memory = case.payload_size >= 64 * 1024,
    });
    defer reply_topic.deinit();

    const latencies = try allocator.alloc(u64, case.iterations);
    defer allocator.free(latencies);

    var pair = try commz.ipc.control.socketPair();
    var ready_pipe: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&ready_pipe) != 0) return error.PipeFailed;

    const pid = std.c.fork();
    if (pid < 0) {
        pair[0].close();
        pair[1].close();
        _ = std.c.close(ready_pipe[0]);
        _ = std.c.close(ready_pipe[1]);
        return error.ForkFailed;
    }

    if (pid == 0) {
        // Child: attach both segments and echo requests.
        pair[0].close();
        _ = std.c.close(ready_pipe[0]);

        var connection = pair[1];
        var request_offer = connection.receiveOffer() catch std.c._exit(10);
        var reply_offer = connection.receiveOffer() catch std.c._exit(11);

        const child_request = commz.shm.Topic.attach(allocator, request_offer.fd, qos) catch std.c._exit(12);
        request_offer.fd = -1;
        const child_reply = commz.shm.Topic.attach(allocator, reply_offer.fd, qos) catch std.c._exit(13);
        reply_offer.fd = -1;
        connection.close();

        pinToCpu(cpu_base + 2);
        var subscriber = child_request.subscriber();
        var publisher = child_reply.publisher();
        var zero: [commz.abi.inline_payload_capacity]u8 = [_]u8{0} ** commz.abi.inline_payload_capacity;

        var ready: u8 = 1;
        _ = std.c.write(ready_pipe[1], @ptrCast(&ready), 1);
        _ = std.c.close(ready_pipe[1]);

        const total = case.warmup + case.iterations;
        var i: usize = 0;
        while (i < total) : (i += 1) {
            const received = (subscriber.takeSpinBlocking(5_000_000_000, spin_ns) catch
                std.c._exit(20)) orelse std.c._exit(21);
            const length = received.payload.len;
            var sample = received;
            sample.release();

            publishPayload(&publisher, zero[0..], length, length <= inline_limit);
        }
        std.c._exit(0);
    }

    // Parent: send the segment offers, wait for the child, then measure.
    pair[1].close();
    _ = std.c.close(ready_pipe[1]);
    var connection = pair[0];
    try sendTopicOffer(&connection, request_topic);
    try sendTopicOffer(&connection, reply_topic);

    var ready: [1]u8 = undefined;
    _ = try std.posix.read(ready_pipe[0], &ready);
    _ = std.c.close(ready_pipe[0]);
    connection.close();

    pinToCpu(cpu_base);
    var publisher = request_topic.publisher();
    var subscriber = reply_topic.subscriber();
    var zero: [commz.abi.inline_payload_capacity]u8 = [_]u8{0} ** commz.abi.inline_payload_capacity;
    const use_inline = case.payload_size <= inline_limit;

    const total = case.warmup + case.iterations;
    var i: usize = 0;
    var loop_start: u64 = 0;
    while (i < total) : (i += 1) {
        const start = if (total_timing) 0 else platform.monotonicNanos();
        if (total_timing and i == case.warmup) loop_start = platform.monotonicNanos();
        publishPayload(&publisher, zero[0..], case.payload_size, use_inline);

        const received = (subscriber.takeSpinBlocking(5_000_000_000, spin_ns) catch
            @panic("mp requester take failed")) orelse @panic("mp requester timeout");
        var sample = received;
        sample.release();

        if (!total_timing and i >= case.warmup) {
            latencies[i - case.warmup] = platform.monotonicNanos() - start;
        }
    }
    const loop_ns: u64 = if (total_timing) platform.monotonicNanos() - loop_start else 0;

    var status: c_int = -1;
    _ = std.c.waitpid(pid, &status, 0);
    if (status != 0) return error.ChildFailed;

    var average: u64 = 0;
    if (total_timing) {
        average = loop_ns / case.iterations;
    } else {
        std.mem.sort(u64, latencies, {}, std.sort.asc(u64));
        var total_ns: u128 = 0;
        for (latencies) |latency| total_ns += latency;
        average = @intCast(total_ns / latencies.len);
    }

    std.debug.print(
        "multiprocess payload={d:>7}B iterations={d:>9} avg={d:>6}ns p50={d:>6}ns p99={d:>6}ns p999={d:>7}ns oneway_avg={d:>6}ns\n",
        .{
            case.payload_size,
            case.iterations,
            average,
            if (total_timing) 0 else percentile(latencies, 50),
            if (total_timing) 0 else percentile(latencies, 99),
            if (total_timing) 0 else percentile(latencies, 999),
            average / 2,
        },
    );
}

fn rpcEcho(
    ctx: ?*anyopaque,
    call: *commz.rpc.CallContext,
    request: []const u8,
    replies: *commz.rpc.ReplySink,
) !void {
    _ = ctx;
    _ = call;
    try replies.sendFinal(request);
}

const RpcServerContext = struct {
    server: *commz.rpc.Server,
    iterations: usize,
    warmup: usize,
    elapsed_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

fn rpcServerRun(ctx: *RpcServerContext) void {
    pinToCpu(cpu_base + 2);
    var i: usize = 0;
    const start = platform.monotonicNanos();
    while (i < ctx.warmup + ctx.iterations) : (i += 1) {
        _ = ctx.server.serveOnce(5_000_000_000) catch @panic("rpc serve failed");
    }
    ctx.elapsed_ns.store(platform.monotonicNanos() - start, .release);
}

const FanoutThroughputContext = struct {
    topic: *commz.shm.Topic,
    iterations: usize,
    subscribers: usize,
    batch: usize,
    spin_ns: u64,
    timeout_ns: u64,
    ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    acks: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    errors: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

fn fanoutThroughputSubscriber(ctx: *FanoutThroughputContext, id: usize) void {
    pinToCpu(cpu_base + 2 + @as(u32, @intCast(id)) * 2);
    var subscriber = ctx.topic.subscribe() catch {
        _ = ctx.errors.fetchAdd(1, .acq_rel);
        return;
    };
    defer subscriber.deinit();
    _ = ctx.ready.fetchAdd(1, .acq_rel);
    while (ctx.ready.load(.acquire) < ctx.subscribers + 1) std.atomic.spinLoopHint();

    var batch: [128]commz.shm.Received = undefined;
    var received: usize = 0;
    const limit = @min(ctx.batch, batch.len);
    while (received < ctx.iterations) {
        const taken = subscriber.takeBatch(batch[0..limit]) catch {
            _ = ctx.errors.fetchAdd(1, .acq_rel);
            return;
        };
        if (taken == 0) {
            if (ctx.stop.load(.acquire)) break;
            std.atomic.spinLoopHint();
            continue;
        }
        commz.shm.Received.releaseBatch(batch[0..taken]);
        received += taken;
        _ = ctx.acks.fetchAdd(taken, .acq_rel);
    }
}

fn runFanoutThroughput(
    allocator: std.mem.Allocator,
    payload_size: usize,
    iterations: usize,
    subscribers: usize,
    batch_size: usize,
    blocks: u64,
    ring_capacity: u64,
    untrusted: bool,
) !void {
    if (subscribers == 0 or subscribers > commz.abi.max_fanout_subscribers) {
        return error.InvalidSubscriberCount;
    }
    const block_size = benchBlockSize(payload_size);
    const topic = try commz.shm.Topic.create(allocator, .{
        .name = "bench/fanout-throughput",
        .block_size = block_size,
        .block_count = blocks,
        .ring_capacity = ring_capacity,
        .spsc = true,
        .track_stats = false,
        .max_subscribers = @intCast(subscribers),
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block, .liveliness = .manual_by_node },
    });
    defer topic.deinit();

    var ctx = FanoutThroughputContext{
        .topic = topic,
        .iterations = iterations,
        .subscribers = subscribers,
        .batch = @max(batch_size, 1),
        .spin_ns = 5_000_000,
        .timeout_ns = 5_000_000_000,
    };
    var threads: [commz.abi.max_fanout_subscribers]std.Thread = undefined;
    for (0..subscribers) |index| {
        threads[index] = try std.Thread.spawn(.{}, fanoutThroughputSubscriber, .{ &ctx, index });
    }
    _ = ctx.ready.fetchAdd(1, .acq_rel);
    while (ctx.ready.load(.acquire) < subscribers + 1) std.atomic.spinLoopHint();

    pinToCpu(cpu_base);
    var publisher = topic.publisher();
    var loans: [128]commz.shm.Loan = undefined;
    const batch_limit = @min(ctx.batch, loans.len);
    var produced: usize = 0;
    const start = platform.monotonicNanos();
    while (produced < iterations) {
        const want = @min(batch_limit, iterations - produced);
        const count = publisher.loanBatchSized(loans[0..want], payload_size) catch
            @panic("fanout throughput loanBatchSized failed");
        if (count == 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        const pushed = if (untrusted)
            publisher.publishBatch(loans[0..count]) catch
                @panic("fanout throughput publishBatch failed")
        else
            publisher.publishBatchTrusted(loans[0..count]) catch
                @panic("fanout throughput publishBatchTrusted failed");
        produced += pushed;
        if (pushed < count) {
            for (loans[pushed..count]) |*pending| publisher.cancel(pending);
        }
    }

    const target = iterations * subscribers;
    const deadline = platform.monotonicNanos() + 5_000_000_000;
    while (ctx.acks.load(.acquire) < target) {
        if (platform.monotonicNanos() > deadline) break;
        std.atomic.spinLoopHint();
    }
    const elapsed = platform.monotonicNanos() - start;
    ctx.stop.store(true, .release);
    for (0..subscribers) |thread_index| threads[thread_index].join();
    if (ctx.errors.load(.acquire) != 0) return error.FanoutSubscriberFailed;

    const seconds = @as(f64, @floatFromInt(elapsed)) / 1_000_000_000.0;
    std.debug.print(
        "fanout-throughput subscribers={d} payload={d:>7}B batch={d:>3} path={s} iterations={d:>9} elapsed={d:.3}ms msgs/s={d:.3}M\n",
        .{
            subscribers,
            payload_size,
            batch_size,
            if (untrusted) "validated" else "trusted",
            iterations,
            seconds * 1000.0,
            @as(f64, @floatFromInt(iterations)) / seconds / 1_000_000.0,
        },
    );
}

const FanoutContext = struct {
    topic: *commz.shm.Topic,
    iterations: usize,
    subscribers: usize,
    spin_ns: u64,
    timeout_ns: u64,
    ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    acks: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    errors: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

fn fanoutSubscriber(ctx: *FanoutContext, id: usize) void {
    pinToCpu(cpu_base + 2 + @as(u32, @intCast(id)) * 2);
    var subscriber = ctx.topic.subscribe() catch {
        _ = ctx.errors.fetchAdd(1, .acq_rel);
        return;
    };
    defer subscriber.deinit();
    _ = ctx.ready.fetchAdd(1, .acq_rel);
    while (ctx.ready.load(.acquire) < ctx.subscribers + 1) std.atomic.spinLoopHint();

    while (!ctx.stop.load(.acquire)) {
        const maybe = subscriber.takeSpinBlocking(ctx.timeout_ns, ctx.spin_ns) catch |err| {
            std.debug.print("fanout subscriber slot={d} error={s}\n", .{ subscriber.slot_index, @errorName(err) });
            _ = ctx.errors.fetchAdd(1, .acq_rel);
            return;
        };
        if (maybe) |received| {
            var sample = received;
            sample.release();
            _ = ctx.acks.fetchAdd(1, .acq_rel);
        }
    }
}

/// Publish-to-all latency: one publisher, N fan-out subscribers. The publisher
/// waits until every subscriber has taken and released the sample before
/// starting the next iteration, so the number is a full fan-out round trip.
fn runFanout(
    allocator: std.mem.Allocator,
    payload_size: usize,
    iterations: usize,
    subscribers: usize,
    spin_ns: u64,
    blocks: u64,
    ring_capacity: u64,
) !void {
    if (subscribers == 0 or subscribers > commz.abi.max_fanout_subscribers) {
        return error.InvalidSubscriberCount;
    }
    const block_size = benchBlockSize(payload_size);
    const topic = try commz.shm.Topic.create(allocator, .{
        .name = "bench/fanout",
        .block_size = block_size,
        .block_count = blocks,
        .ring_capacity = ring_capacity,
        .spsc = true,
        .track_stats = false,
        .max_subscribers = @intCast(subscribers),
        .subscriber_overflow = .drop_newest,
        .qos = .{ .history = .keep_all, .overflow = .block, .liveliness = .manual_by_node },
    });
    defer topic.deinit();

    var ctx = FanoutContext{
        .topic = topic,
        .iterations = iterations,
        .subscribers = subscribers,
        .spin_ns = spin_ns,
        .timeout_ns = 100_000_000,
    };
    var threads: [commz.abi.max_fanout_subscribers]std.Thread = undefined;
    for (0..subscribers) |index| {
        threads[index] = try std.Thread.spawn(.{}, fanoutSubscriber, .{ &ctx, index });
    }
    _ = ctx.ready.fetchAdd(1, .acq_rel);
    while (ctx.ready.load(.acquire) < subscribers + 1) std.atomic.spinLoopHint();

    pinToCpu(cpu_base);
    const latencies = try allocator.alloc(u64, iterations);
    defer allocator.free(latencies);
    var publisher = topic.publisher();
    var index: usize = 0;
    while (index < iterations) : (index += 1) {
        const start = platform.monotonicNanos();
        var loan = try publisher.loan();
        try loan.setLength(@intCast(payload_size));
        try std.testing.expectEqual(commz.shm.PublishResult.published, try publisher.publish(&loan));
        const target = (index + 1) * subscribers;
        const deadline = platform.monotonicNanos() + 5_000_000_000;
        while (ctx.acks.load(.acquire) < target) {
            if (platform.monotonicNanos() > deadline) {
                std.debug.print("fanout timeout index={d} acks={d} target={d}\n", .{ index, ctx.acks.load(.acquire), target });
                const slots = topic.segment.subscriberSlots();
                var s: u32 = 0;
                while (s < topic.max_subscribers) : (s += 1) {
                    std.debug.print("  slot {d} state={d} head={d} tail={d}\n", .{
                        s, slots[s].state.load(.acquire), slots[s].ring_head.load(.acquire), slots[s].ring_tail.load(.acquire),
                    });
                }
                return error.FanoutTimeout;
            }
            std.atomic.spinLoopHint();
        }
        latencies[index] = platform.monotonicNanos() - start;
    }
    ctx.stop.store(true, .release);
    for (0..subscribers) |thread_index| threads[thread_index].join();
    if (ctx.errors.load(.acquire) != 0) return error.FanoutSubscriberFailed;

    std.mem.sort(u64, latencies, {}, std.sort.asc(u64));
    var total_ns: u128 = 0;
    for (latencies) |latency| total_ns += latency;
    const average = total_ns / latencies.len;
    std.debug.print(
        "fanout subscribers={d} payload={d:>7}B iterations={d:>9} avg={d:>6}ns p50={d:>6}ns p99={d:>6}ns oneway_avg={d:>6}ns\n",
        .{
            subscribers,
            payload_size,
            iterations,
            average,
            percentile(latencies, 50),
            percentile(latencies, 99),
            average / 2,
        },
    );
}

fn runRpc(
    allocator: std.mem.Allocator,
    payload_size: usize,
    iterations: usize,
    warmup: usize,
    spin_ns: u64,
    copy_reply: bool,
    use_request_loan: bool,
    sequential: bool,
    blocks: u64,
    total_timing: bool,
) !void {
    const methods = [_]commz.rpc.service.Method{.{ .id = 1, .name = "echo" }};
    const descriptor = commz.rpc.service.Service{
        .name = "bench-rpc",
        .interface_id = 1,
        .methods = &methods,
    };
    const handlers = [_]commz.rpc.HandlerEntry{.{ .method = methods[0], .handler = rpcEcho }};

    // The RPC header lives in the block-header metadata scratch area, so the
    // block only needs the block header plus the application payload.
    const block_size = benchBlockSize(payload_size);
    const server = try commz.rpc.Server.create(allocator, descriptor, &handlers, null, .{
        .block_size = block_size,
        // One request and one reply in flight by default; larger block counts
        // exercise the ring path for a general-service comparison.
        .block_count = blocks,
        .ring_capacity = 8,
        .qos = .{
            .history = .keep_all,
            .overflow = .block,
            .reliability = .reliable,
            .liveliness = .manual_by_node,
        },
        .spsc = true,
        .track_stats = false,
        .spin_ns = spin_ns,
    });
    defer server.deinit();

    const client = try commz.rpc.Client.initFromServer(allocator, server, .{
        .timeout_ns = 5_000_000_000,
        .spin_ns = spin_ns,
    });
    defer client.deinit();

    const payload = try allocator.alloc(u8, payload_size);
    defer allocator.free(payload);
    @memset(payload, 0);
    const out = try allocator.alloc(u8, payload_size);
    defer allocator.free(out);
    const latencies = try allocator.alloc(u64, iterations);
    defer allocator.free(latencies);

    var server_ctx = RpcServerContext{
        .server = server,
        .iterations = iterations,
        .warmup = warmup,
    };
    const server_thread: ?std.Thread = if (sequential)
        null
    else
        try std.Thread.spawn(.{}, rpcServerRun, .{&server_ctx});

    pinToCpu(cpu_base);
    const total = warmup + iterations;
    var i: usize = 0;
    var loop_start: u64 = 0;
    while (i < total) : (i += 1) {
        const start = if (total_timing) 0 else platform.monotonicNanos();
        if (total_timing and i == warmup) loop_start = platform.monotonicNanos();
        if (sequential) {
            var request = client.loanRequest(1, payload_size) catch @panic("rpc loanRequest failed");
            const request_id = request.send() catch @panic("rpc request send failed");
            _ = server.serveOnce(5_000_000_000) catch @panic("rpc serve failed");
            var view = client.receiveReplyView(request_id, 5_000_000_000) catch @panic("rpc reply view failed");
            if (view.status != .ok or view.payload.len != payload_size) @panic("rpc loan reply status");
            view.release();
        } else if (copy_reply) {
            const result = client.call(1, payload, out, 5_000_000_000) catch @panic("rpc call failed");
            if (result.status != .ok or result.written != payload_size) @panic("rpc call status");
        } else if (use_request_loan) {
            var request = client.loanRequest(1, payload_size) catch @panic("rpc loanRequest failed");
            const request_id = request.send() catch @panic("rpc request send failed");
            var view = client.receiveReplyView(request_id, 5_000_000_000) catch @panic("rpc reply view failed");
            if (view.status != .ok or view.payload.len != payload_size) @panic("rpc loan reply status");
            view.release();
        } else {
            var view = client.callView(1, payload, 5_000_000_000) catch @panic("rpc callView failed");
            if (view.status != .ok or view.payload.len != payload_size) @panic("rpc callView status");
            view.release();
        }
        if (!total_timing and i >= warmup) {
            latencies[i - warmup] = platform.monotonicNanos() - start;
        }
    }
    const loop_ns: u64 = if (total_timing) platform.monotonicNanos() - loop_start else 0;
    if (server_thread) |thread| thread.join();

    var average: u64 = 0;
    if (total_timing) {
        average = loop_ns / iterations;
    } else {
        std.mem.sort(u64, latencies, {}, std.sort.asc(u64));
        var total_ns: u128 = 0;
        for (latencies) |latency| total_ns += latency;
        average = @intCast(total_ns / latencies.len);
    }

    const server_elapsed = server_ctx.elapsed_ns.load(.acquire);
    const server_avg = if (sequential) 0 else server_elapsed / @max(total, 1);
    std.debug.print(
        "rpc copy={} loan={} seq={} payload={d:>7}B iterations={d:>9} avg={d:>6}ns p50={d:>6}ns p99={d:>6}ns p999={d:>7}ns oneway_avg={d:>6}ns server_avg={d:>6}ns\n",
        .{
            copy_reply,
            use_request_loan,
            sequential,
            payload_size,
            iterations,
            average,
            if (total_timing) 0 else percentile(latencies, 50),
            if (total_timing) 0 else percentile(latencies, 99),
            if (total_timing) 0 else percentile(latencies, 999),
            average / 2,
            server_avg,
        },
    );
}

const MpmcContext = struct {
    topic: *commz.shm.Topic,
    payload_size: usize,
    iterations: usize,
    producers: usize,
    consumers: usize,
    inline_limit: u16,
    spin_ns: u64,
    batch_size: usize,
    ready: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    ready_target: u32,
    go: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    consumed: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    producers_done: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
};

fn waitForGo(ctx: *MpmcContext) void {
    _ = ctx.ready.fetchAdd(1, .acq_rel);
    while (ctx.ready.load(.acquire) < ctx.ready_target) std.atomic.spinLoopHint();
    while (!ctx.go.load(.acquire)) std.atomic.spinLoopHint();
}

fn mpmcProducer(ctx: *MpmcContext, index: usize) void {
    pinToCpu(@intCast(cpu_base + index * 2));
    var publisher = ctx.topic.publisher();
    var zero: [commz.abi.inline_payload_capacity]u8 = [_]u8{0} ** commz.abi.inline_payload_capacity;
    var loans: [128]commz.shm.Loan = undefined;
    const use_inline = ctx.payload_size <= ctx.inline_limit;
    waitForGo(ctx);

    const per = ctx.iterations / ctx.producers;
    const start_index = index * per;
    const end_index = if (index + 1 == ctx.producers) ctx.iterations else start_index + per;
    var i = start_index;
    while (i < end_index) {
        if (use_inline) {
            publishPayload(&publisher, zero[0..], ctx.payload_size, true);
            i += 1;
            continue;
        }

        const want = @min(ctx.batch_size, end_index - i);
        const count = publisher.loanBatchSized(loans[0..want], ctx.payload_size) catch
            @panic("mpmc loanBatchSized failed");
        if (count == 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        const pushed = publisher.publishBatchTrusted(loans[0..count]) catch @panic("mpmc publishBatch failed");
        i += pushed;
        if (pushed < count) {
            for (loans[pushed..count]) |*loan| publisher.cancel(loan);
        }
    }
    _ = ctx.producers_done.fetchAdd(1, .acq_rel);
}

fn mpmcConsumer(ctx: *MpmcContext, index: usize) void {
    pinToCpu(@intCast(cpu_base + (ctx.producers + index) * 2));
    var subscriber = ctx.topic.subscriber();
    var batch: [128]commz.shm.Received = undefined;
    waitForGo(ctx);

    while (true) {
        if (ctx.consumed.load(.acquire) >= ctx.iterations) break;
        const count = subscriber.takeBatch(batch[0..ctx.batch_size]) catch @panic("mpmc take failed");
        if (count > 0) {
            commz.shm.Received.releaseBatch(batch[0..count]);
            _ = ctx.consumed.fetchAdd(count, .acq_rel);
        } else {
            if (ctx.producers_done.load(.acquire) == ctx.producers and
                ctx.consumed.load(.acquire) >= ctx.iterations) break;
            std.atomic.spinLoopHint();
        }
    }
}

fn runMpmc(
    allocator: std.mem.Allocator,
    payload_size: usize,
    iterations: usize,
    producers: usize,
    consumers: usize,
    spin_ns: u64,
    inline_limit: u16,
    batch_override: usize,
) !void {
    const block_size = benchBlockSize(payload_size);
    const block_count: u64 = if (payload_size <= 64 * 1024) 1024 else 256;
    const qos: commz.Qos = .{
        .history = .keep_all,
        .overflow = .block,
        .reliability = .reliable,
        .liveliness = .manual_by_node,
    };
    const topic = try commz.shm.Topic.create(allocator, .{
        .name = "bench/mpmc",
        .block_size = block_size,
        .block_count = block_count,
        .ring_capacity = block_count,
        .qos = qos,
        .spsc = false,
        .track_stats = false,
        // Block-only so consumers can use the MPMC batch pop path.
        .inline_max_bytes = 0,
        .prefault = payload_size >= 64 * 1024,
        .lock_memory = payload_size >= 64 * 1024,
    });
    defer topic.deinit();

    var ctx = MpmcContext{
        .topic = topic,
        .payload_size = payload_size,
        .iterations = iterations,
        .producers = producers,
        .consumers = consumers,
        .inline_limit = inline_limit,
        .spin_ns = spin_ns,
        // MPMC contention amortizes better with a larger batch than SPSC:
        // 128 for small payloads, 32 for the 256-block large-payload ring.
        .batch_size = if (batch_override > 0)
            effectiveBatchSize(payload_size, batch_override)
        else if (payload_size <= 64 * 1024)
            128
        else
            32,
        .ready_target = @intCast(producers + consumers),
    };

    var threads = std.ArrayList(std.Thread).empty;
    defer threads.deinit(allocator);

    var index: usize = 0;
    while (index < producers) : (index += 1) {
        try threads.append(allocator, try std.Thread.spawn(.{}, mpmcProducer, .{ &ctx, index }));
    }
    index = 0;
    while (index < consumers) : (index += 1) {
        try threads.append(allocator, try std.Thread.spawn(.{}, mpmcConsumer, .{ &ctx, index }));
    }

    while (ctx.ready.load(.acquire) < ctx.ready_target) std.atomic.spinLoopHint();
    const start = platform.monotonicNanos();
    ctx.go.store(true, .release);

    for (threads.items) |thread| thread.join();
    const elapsed_ns = platform.monotonicNanos() - start;
    const messages_per_second = if (elapsed_ns == 0)
        0
    else
        @as(f64, @floatFromInt(iterations)) * 1_000_000_000.0 / @as(f64, @floatFromInt(elapsed_ns));
    const megabytes_per_second = messages_per_second * @as(f64, @floatFromInt(payload_size)) / (1024.0 * 1024.0);

    std.debug.print(
        "mpmc producers={d} consumers={d} payload={d:>7}B iterations={d:>9} elapsed={d:>9.3}ms msgs/s={d:>8.3}M MB/s={d:>8.3}\n",
        .{
            producers,
            consumers,
            payload_size,
            iterations,
            @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0,
            messages_per_second / 1_000_000.0,
            megabytes_per_second,
        },
    );
}

fn runProcessThroughput(
    allocator: std.mem.Allocator,
    payload_size: usize,
    iterations: usize,
    inline_limit: u16,
    batch_override: usize,
) !void {
    const batch_size = effectiveBatchSize(payload_size, batch_override);
    const block_size = benchBlockSize(payload_size);
    const block_count: u64 = if (payload_size <= 64 * 1024) 1024 else 256;
    const effective_inline: u16 = if (payload_size <= inline_limit) inline_limit else 0;
    const qos: commz.Qos = .{
        .history = .keep_all,
        .overflow = .block,
        .reliability = .reliable,
        .liveliness = .manual_by_node,
    };
    const topic = try commz.shm.Topic.create(allocator, .{
        .name = "bench/proc-throughput",
        .block_size = block_size,
        .block_count = block_count,
        .ring_capacity = block_count,
        .qos = qos,
        .spsc = true,
        .track_stats = false,
        .inline_max_bytes = effective_inline,
        .prefault = payload_size >= 64 * 1024,
        .lock_memory = payload_size >= 64 * 1024,
    });
    defer topic.deinit();

    var pair = try commz.ipc.control.socketPair();
    var ready_pipe: [2]std.posix.fd_t = undefined;
    if (std.c.pipe(&ready_pipe) != 0) return error.PipeFailed;

    const pid = std.c.fork();
    if (pid < 0) {
        pair[0].close();
        pair[1].close();
        _ = std.c.close(ready_pipe[0]);
        _ = std.c.close(ready_pipe[1]);
        return error.ForkFailed;
    }

    if (pid == 0) {
        pair[0].close();
        _ = std.c.close(ready_pipe[0]);

        var connection = pair[1];
        var offer = connection.receiveOffer() catch std.c._exit(10);
        const child_topic = commz.shm.Topic.attach(allocator, offer.fd, qos) catch std.c._exit(11);
        offer.fd = -1;
        connection.close();

        pinToCpu(cpu_base + 2);
        var publisher = child_topic.publisher();
        var zero: [commz.abi.inline_payload_capacity]u8 = [_]u8{0} ** commz.abi.inline_payload_capacity;
        const use_inline = payload_size <= inline_limit;
        var loans: [128]commz.shm.Loan = undefined;
        var inline_slices: [128][]const u8 = undefined;
        for (&inline_slices) |*slice| slice.* = zero[0..payload_size];

        var ready: u8 = 1;
        _ = std.c.write(ready_pipe[1], @ptrCast(&ready), 1);
        _ = std.c.close(ready_pipe[1]);

        var produced: usize = 0;
        while (produced < iterations) {
            if (use_inline) {
                const want = @min(batch_size, iterations - produced);
                const pushed = publisher.publishSliceBatch(inline_slices[0..want]) catch std.c._exit(14);
                if (pushed == 0) {
                    std.Thread.yield() catch {};
                    continue;
                }
                produced += pushed;
                continue;
            }

            const want = @min(batch_size, iterations - produced);
            const count = publisher.loanBatchSized(loans[0..want], payload_size) catch std.c._exit(12);
            if (count == 0) {
                std.Thread.yield() catch {};
                continue;
            }
            const pushed = publisher.publishBatchTrusted(loans[0..count]) catch std.c._exit(13);
            produced += pushed;
            if (pushed < count) {
                for (loans[pushed..count]) |*loan| publisher.cancel(loan);
            }
        }
        std.c._exit(0);
    }

    pair[1].close();
    _ = std.c.close(ready_pipe[1]);
    var connection = pair[0];
    try sendTopicOffer(&connection, topic);
    var ready: [1]u8 = undefined;
    _ = try std.posix.read(ready_pipe[0], &ready);
    _ = std.c.close(ready_pipe[0]);
    connection.close();

    pinToCpu(cpu_base);
    var subscriber = topic.subscriber();
    var batch: [128]commz.shm.Received = undefined;
    const start = platform.monotonicNanos();
    var consumed: usize = 0;
    while (consumed < iterations) {
        const count = subscriber.takeBatch(batch[0..batch_size]) catch @panic("process throughput take failed");
        if (count > 0) {
            commz.shm.Received.releaseBatch(batch[0..count]);
            consumed += count;
        } else {
            if (platform.monotonicNanos() - start > 10_000_000_000) {
                @panic("process throughput timeout");
            }
            std.Thread.yield() catch {};
        }
    }
    const elapsed_ns = platform.monotonicNanos() - start;

    var status: c_int = -1;
    _ = std.c.waitpid(pid, &status, 0);
    if (status != 0) return error.ChildFailed;

    const messages_per_second = if (elapsed_ns == 0)
        0
    else
        @as(f64, @floatFromInt(iterations)) * 1_000_000_000.0 / @as(f64, @floatFromInt(elapsed_ns));
    const megabytes_per_second = messages_per_second * @as(f64, @floatFromInt(payload_size)) / (1024.0 * 1024.0);

    std.debug.print(
        "process-throughput payload={d:>7}B iterations={d:>9} elapsed={d:>9.3}ms msgs/s={d:>8.3}M MB/s={d:>8.3}\n",
        .{
            payload_size,
            iterations,
            @as(f64, @floatFromInt(elapsed_ns)) / 1_000_000.0,
            messages_per_second / 1_000_000.0,
            megabytes_per_second,
        },
    );
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;

    var payload_size: ?usize = null;
    var iterations: ?usize = null;
    var warmup: ?usize = null;
    var spin_ns: u64 = 200_000;
    var inline_limit: u16 = 0;
    var batch_override: usize = 0;
    var throughput_mode = false;
    var process_mode = false;
    var process_throughput_mode = false;
    var rpc_mode = false;
    var rpc_copy_mode = false;
    var rpc_loan_mode = false;
    var rpc_seq_mode = false;
    var mpmc_mode = false;
    var producers: usize = 2;
    var consumers: usize = 2;
    var latency_blocks: u64 = 1;
    var latency_ring: u64 = 8;
    var latency_stats = false;
    var trusted_local = false;
    var total_timing = false;
    var fanout_subscribers: usize = 0;
    var fanout_throughput_mode = false;
    var fanout_untrusted = false;
    var rpc_blocks: u64 = 1;

    var arg_it = try std.process.Args.Iterator.initAllocator(init.args, allocator);
    defer arg_it.deinit();
    _ = arg_it.next();
    while (arg_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--payload")) {
            const value = arg_it.next() orelse return error.MissingValue;
            payload_size = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--iterations")) {
            const value = arg_it.next() orelse return error.MissingValue;
            iterations = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--warmup")) {
            const value = arg_it.next() orelse return error.MissingValue;
            warmup = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--spins")) {
            const value = arg_it.next() orelse return error.MissingValue;
            spin_ns = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, arg, "--inline")) {
            const value = arg_it.next() orelse return error.MissingValue;
            inline_limit = try std.fmt.parseInt(u16, value, 10);
        } else if (std.mem.eql(u8, arg, "--batch")) {
            const value = arg_it.next() orelse return error.MissingValue;
            batch_override = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--throughput")) {
            throughput_mode = true;
        } else if (std.mem.eql(u8, arg, "--processes")) {
            process_mode = true;
        } else if (std.mem.eql(u8, arg, "--process-throughput")) {
            process_throughput_mode = true;
        } else if (std.mem.eql(u8, arg, "--rpc")) {
            rpc_mode = true;
        } else if (std.mem.eql(u8, arg, "--rpc-copy")) {
            rpc_copy_mode = true;
        } else if (std.mem.eql(u8, arg, "--rpc-loan")) {
            rpc_loan_mode = true;
        } else if (std.mem.eql(u8, arg, "--rpc-seq")) {
            rpc_seq_mode = true;
        } else if (std.mem.eql(u8, arg, "--cpu-base")) {
            const value = arg_it.next() orelse return error.MissingValue;
            cpu_base = try std.fmt.parseInt(u32, value, 10);
        } else if (std.mem.eql(u8, arg, "--mpmc")) {
            mpmc_mode = true;
        } else if (std.mem.eql(u8, arg, "--producers")) {
            const value = arg_it.next() orelse return error.MissingValue;
            producers = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--consumers")) {
            const value = arg_it.next() orelse return error.MissingValue;
            consumers = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--blocks")) {
            const value = arg_it.next() orelse return error.MissingValue;
            latency_blocks = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, arg, "--ring")) {
            const value = arg_it.next() orelse return error.MissingValue;
            latency_ring = try std.fmt.parseInt(u64, value, 10);
        } else if (std.mem.eql(u8, arg, "--stats")) {
            latency_stats = true;
        } else if (std.mem.eql(u8, arg, "--trusted-local")) {
            trusted_local = true;
        } else if (std.mem.eql(u8, arg, "--total-timing")) {
            total_timing = true;
        } else if (std.mem.eql(u8, arg, "--exact-blocks")) {
            exact_blocks = true;
        } else if (std.mem.eql(u8, arg, "--fanout")) {
            const value = arg_it.next() orelse return error.MissingValue;
            fanout_subscribers = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--fanout-throughput")) {
            fanout_throughput_mode = true;
        } else if (std.mem.eql(u8, arg, "--fanout-untrusted")) {
            fanout_untrusted = true;
        } else if (std.mem.eql(u8, arg, "--rpc-blocks")) {
            const value = arg_it.next() orelse return error.MissingValue;
            rpc_blocks = try std.fmt.parseInt(u64, value, 10);
        }
    }

    if (inline_limit > commz.abi.inline_payload_capacity) {
        return error.InlineLimitTooLarge;
    }

    if (fanout_throughput_mode) {
        const payload = payload_size orelse 64;
        const count = iterations orelse 2_000_000;
        const subs = if (fanout_subscribers == 0) 2 else fanout_subscribers;
        const batch = if (batch_override == 0) 64 else batch_override;
        // Fan-out throughput needs room for a batch in every subscriber ring;
        // use larger defaults unless the caller overrode them.
        const blocks = if (latency_blocks == 1) 1024 else latency_blocks;
        const ring = if (latency_ring == 8) 1024 else latency_ring;
        std.debug.print("commz local IPC fan-out throughput benchmark (1 publisher, {d} subscribers)\n", .{subs});
        try runFanoutThroughput(allocator, payload, count, subs, batch, blocks, ring, fanout_untrusted);
        return;
    }

    if (fanout_subscribers > 0) {
        const payload = payload_size orelse 64;
        const count = iterations orelse 200_000;
        std.debug.print("commz local IPC fan-out benchmark (1 publisher, {d} subscribers, CPUs {d}/{d})\n", .{ fanout_subscribers, cpu_base, cpu_base + 2 });
        try runFanout(allocator, payload, count, fanout_subscribers, spin_ns, latency_blocks, latency_ring);
        return;
    }

    if (rpc_mode) {
        const payload = payload_size orelse 64;
        const count = iterations orelse 1_000_000;
        std.debug.print("commz minimal RPC request/reply benchmark (client/server, CPUs {d}/{d})\n", .{ cpu_base, cpu_base + 2 });
        try runRpc(allocator, payload, count, warmup orelse 10_000, spin_ns, rpc_copy_mode, rpc_loan_mode, rpc_seq_mode, rpc_blocks, total_timing);
        return;
    }

    if (mpmc_mode) {
        if (producers == 0 or consumers == 0) return error.InvalidThreadCount;
        const payload = payload_size orelse 64;
        const count = iterations orelse 2_000_000;
        std.debug.print("commz local IPC MPMC throughput benchmark\n", .{});
        try runMpmc(allocator, payload, count, producers, consumers, spin_ns, inline_limit, batch_override);
        return;
    }

    if (throughput_mode) {
        const payload = payload_size orelse 64;
        const count = iterations orelse 2_000_000;
        std.debug.print("commz local IPC throughput benchmark (1 producer, 1 consumer, CPUs {d}/{d})\n", .{ cpu_base, cpu_base + 2 });
        try runThroughput(allocator, payload, count, spin_ns, inline_limit, batch_override);
        return;
    }

    if (process_throughput_mode) {
        const payload = payload_size orelse 64;
        const count = iterations orelse 2_000_000;
        std.debug.print("commz cross-process throughput benchmark (child producer, parent consumer)\n", .{});
        try runProcessThroughput(allocator, payload, count, inline_limit, batch_override);
        return;
    }

    if (process_mode) {
        std.debug.print("commz local IPC multi-process ping-pong benchmark (parent/child, CPUs {d}/{d})\n", .{ cpu_base, cpu_base + 2 });
        if (payload_size) |payload| {
            const case = Case{
                .payload_size = payload,
                .iterations = iterations orelse 1_000_000,
                .warmup = warmup orelse 10_000,
            };
            try runMultiProcess(allocator, case, spin_ns, inline_limit, latency_blocks, latency_ring, total_timing);
            return;
        }
        for (cases) |case| {
            try runMultiProcess(allocator, case, spin_ns, inline_limit, latency_blocks, latency_ring, total_timing);
        }
        return;
    }

    std.debug.print("commz local IPC ping-pong benchmark (2 threads, CPUs {d}/{d})\n", .{ cpu_base, cpu_base + 2 });
    if (payload_size) |payload| {
        const case = Case{
            .payload_size = payload,
            .iterations = iterations orelse 1_000_000,
            .warmup = warmup orelse 10_000,
        };
        try runCase(allocator, case, spin_ns, inline_limit, latency_blocks, latency_ring, latency_stats, trusted_local, total_timing);
        return;
    }

    for (cases) |case| {
        try runCase(allocator, case, spin_ns, inline_limit, latency_blocks, latency_ring, latency_stats, trusted_local, total_timing);
    }
}
