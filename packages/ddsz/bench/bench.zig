//! ddsz benchmark harness.
//!
//! Modes:
//!   throughput [domain] [seconds] [payload_bytes]
//!   latency    [domain] [samples]
//!   discovery  [domain]
//!
//! Both endpoints run in this process and communicate over UDP loopback, which
//! is the same transport path used between processes (no shared memory).
//! Set `DDSZ_BENCH_LOCAL_IPC=1` to enable the same-host shared-memory fast path
//! on both participants so UDP and IPC runs use the same harness.

const std = @import("std");
const ddsz = @import("ddsz");

const types = ddsz.rtps.types;

extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*anyopaque;
const MemcmpFn = *const fn (a: [*]const u8, b: [*]const u8, n: usize) callconv(.c) c_int;
var libc_memcmp: ?MemcmpFn = null;
const MemsetFn = *const fn (dst: ?*anyopaque, value: c_int, n: usize) callconv(.c) void;
var libc_memset: ?MemsetFn = null;
const MemcpyFn = *const fn (dst: [*]u8, src: [*]const u8, n: usize) callconv(.c) void;
var libc_memcpy: ?MemcpyFn = null;

/// Fill a loan payload. The reference harness fills its loan with a Rust
/// slice copy (glibc `memcpy`); Zig's `@memset` binds to compiler_rt, which
/// is about 2x slower than glibc's SVE routine for multi-KiB payloads, so
/// the checked throughput shape resolves glibc `memset` the same way.
fn fillPayload(payload: []u8, value: u8) void {
    if (libc_memset) |f| {
        f(payload.ptr, value, payload.len);
        return;
    }
    @memset(payload, value);
}

/// Copy a ping/pong payload into a loan. The reference harness uses Rust's
/// slice copy (glibc `memcpy`); compiler_rt's memcpy costs several
/// microseconds at 64 KiB on this host.
fn copyPayload(dst: []u8, src: []const u8) void {
    if (libc_memcpy) |f| {
        f(dst.ptr, src.ptr, src.len);
        return;
    }
    @memcpy(dst[0..src.len], src);
}

/// Payload comparison for the checked ping-pong. The reference iceoryx2
/// harness compares Rust slices (glibc `bcmp`); for payloads >= 4 KiB this
/// uses the same glibc `memcmp` (resolved via `dlsym`, since a plain extern
/// would bind to Zig's local compiler_rt symbol). Smaller payloads use an
/// inlined 64-byte-chunk scan: Zig's `std.mem.eql` is ~2.5x slower on
/// aarch64 and would otherwise be charged to the middleware.
fn payloadEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    if (a.len >= 4096) {
        if (libc_memcmp) |f| return f(a.ptr, b.ptr, a.len) == 0;
    }
    const V = @Vector(16, u8);
    var i: usize = 0;
    while (i + 64 <= a.len) : (i += 64) {
        const x0 = @as(V, a[i..][0..16].*) ^ @as(V, b[i..][0..16].*);
        const x1 = @as(V, a[i + 16 ..][0..16].*) ^ @as(V, b[i + 16 ..][0..16].*);
        const x2 = @as(V, a[i + 32 ..][0..16].*) ^ @as(V, b[i + 32 ..][0..16].*);
        const x3 = @as(V, a[i + 48 ..][0..16].*) ^ @as(V, b[i + 48 ..][0..16].*);
        if (@reduce(.Or, x0 | x1 | x2 | x3) != 0) return false;
    }
    while (i + 16 <= a.len) : (i += 16) {
        if (@reduce(.Or, @as(V, a[i..][0..16].*) ^ @as(V, b[i..][0..16].*)) != 0) return false;
    }
    if (i < a.len) {
        if (a.len >= 16) {
            const j = a.len - 16;
            if (@reduce(.Or, @as(V, a[j..][0..16].*) ^ @as(V, b[j..][0..16].*)) != 0) return false;
        } else {
            while (i < a.len) : (i += 1) {
                if (a[i] != b[i]) return false;
            }
        }
    }
    return true;
}

/// Validate a received ping: the 4-byte encapsulation prefix is fixed, the
/// timestamp field varies, and the rest must match the pattern buffer.
fn validPingPayload(payload: []const u8, expected: []const u8) bool {
    if (payload.len != expected.len or payload.len < 12) return false;
    if (!std.mem.eql(u8, payload[0..4], &[_]u8{ 0, 1, 0, 0 })) return false;
    return payloadEql(payload[12..], expected[12..]);
}

/// Sequence number carried in the benchmark payload (bytes 4..12).
fn pingSeq(payload: []const u8) u64 {
    if (payload.len < 12) return 0;
    return std.mem.readInt(u64, payload[4..12], .little);
}

/// Large-sample tuning knobs, read from the environment in `main`.
var bench_fragment_size: u16 = 1024;
var bench_max_datagram: usize = 32000;
var bench_sedp_history: usize = 16384;
/// Skip the per-sample sequence scan in the cross-process subscriber; useful
/// for measuring raw delivery throughput without the loss-report overhead.
var bench_drain_count: bool = false;
/// Route same-host user data through the shared-memory local bus.
var bench_local_ipc: bool = false;
var bench_local_ipc_dir_buf: [64]u8 = undefined;
/// Local bus block budget for writers without an XTypes type size.
var bench_local_ipc_max_payload: u32 = 64 * 1024;
/// Payloads at or above this size use the zero-copy reader path.
var bench_local_ipc_zc_threshold: u32 = 4096;
/// Use `writer.loan` instead of `writeBatch` in the cross-process publisher.
var bench_loan_publish: bool = false;
var bench_loan_take: bool = false;
/// Take samples with the lean borrowed-sample API instead of a loan.
var bench_borrow: bool = false;
/// Fill each loan payload with the benchmark pattern (serialization cost).
var bench_serialize: bool = false;
/// Validate payload bytes on the cross-process subscriber (zero-copy read).
var bench_validate: bool = false;
/// Drive the subscriber with `step(0)` instead of the reactor/wake thread.
var bench_spin_step: bool = false;
/// Payload size for the cross-process ping/pong (default 12).
var bench_ping_size: usize = 12;
/// Cross-process ping/pong samples excluded from the percentiles (warmup).
var bench_warmup: usize = 0;
var bench_local_ipc_lean: bool = false;
/// Dynamic local-IPC segment growth for samples larger than the block.
var bench_grow: bool = false;
/// Optional reader history depth for local-IPC topic sizing.
var bench_reader_depth: i32 = 0;
/// Source-timestamp clock mode: auto (lean local-only writers use the
/// coarse clock), coarse (force), or exact (force fine).
var bench_ts_mode: enum { auto, coarse, exact } = .auto;

fn applyLocalIpc(config: *ddsz.ParticipantConfig) void {
    config.track_batch_routes = std.c.getenv("DDSZ_BENCH_ROUTE_STATS") != null;
    config.local_ipc = bench_local_ipc;
    if (bench_local_ipc) {
        // Derive the registry from the domain so cross-process runs share it.
        config.local_ipc_registry_dir = std.fmt.bufPrint(
            &bench_local_ipc_dir_buf,
            "/tmp/ddsz-bench-{d}",
            .{config.domain_id},
        ) catch null;
    }
    config.local_ipc_max_payload = bench_local_ipc_max_payload;
    config.local_ipc_zero_copy_threshold = bench_local_ipc_zc_threshold;
    config.local_ipc_lean = bench_local_ipc_lean;
    config.local_ipc_grow = bench_grow;
    config.coarse_source_timestamps = switch (bench_ts_mode) {
        .auto => null,
        .coarse => true,
        .exact => false,
    };
}

fn printMode() void {
    std.debug.print("mode local_ipc={d} registry=/tmp/ddsz-bench-<domain>\n", .{
        @intFromBool(bench_local_ipc),
    });
}

fn usage() void {
    std.debug.print(
        \\usage: ddsz-bench <throughput|latency|discovery|security> [arg...]
        \\  throughput [domain] [seconds] [payload_bytes] [batch]
        \\  throughput-stepped [domain] [seconds] [payload_bytes] [batch]
        \\  throughput-stepped-batch [domain] [seconds] [payload_bytes] [batch]
        \\  throughput-stepped-reliable [domain] [seconds] [payload_bytes] [batch]
        \\  throughput-loan [domain] [seconds] [payload_bytes] [batch]
        \\  latency    [domain] [samples]
        \\  ping-wait  [domain] [samples]
        \\  pong-wait  [domain] [seconds]
        \\  ack-pub    [domain] [samples] [ack_interval_us]
        \\  ack-sub    [domain] [seconds] [ack_interval_us]
        \\  discovery  [domain]
        \\  scale      [domain] [endpoints]
        \\  scale-late [domain] [endpoints] [late_topic]
        \\  security   [seconds] [payload_bytes] [key_bits]
        \\
    , .{});
}

fn parseU64(arg: ?[:0]const u8, default: u64) !u64 {
    return if (arg) |value| try std.fmt.parseInt(u64, value, 10) else default;
}

/// Measure DDS-Security payload protection throughput (AES-GCM with a
/// prepared session context, the hot path for encrypted user data).
fn securityBench(seconds: u64, payload_size: usize, key_bits: u64) !void {
    const sec = ddsz.dds.security;
    const kind: sec.TransformKind = switch (key_bits) {
        128 => .aes128_gcm,
        256 => .aes256_gcm,
        else => return error.InvalidArguments,
    };
    var master_key: [sec.master_key_size]u8 = undefined;
    var master_salt: [sec.master_key_size]u8 = undefined;
    for (&master_key, 0..) |*b, i| b.* = @intCast(i);
    for (&master_salt, 0..) |*b, i| b.* = @intCast(0x20 + i);

    const session_id: u32 = 0x11223344;
    var ctx = sec.ProtectionContext.init(
        kind,
        1,
        session_id,
        sec.deriveSessionKey(&master_key, &master_salt, session_id, kind),
    );
    defer ctx.deinit();

    const gpa = std.heap.smp_allocator;
    const encoded_buf = try gpa.alloc(u8, sec.payloadLen(payload_size, kind));
    defer gpa.free(encoded_buf);
    const plain_buf = try gpa.alloc(u8, payload_size);
    defer gpa.free(plain_buf);
    const input = try gpa.alloc(u8, payload_size);
    defer gpa.free(input);
    @memset(input, 0x5a);

    const encoded = try sec.encodePayloadInto(&ctx, encoded_buf, input);
    const decoded = try sec.decodePayloadInto(&ctx, plain_buf, encoded);
    if (!std.mem.eql(u8, input, decoded)) return error.SecurityRoundTripFailed;

    const budget_ns: i64 = @intCast(seconds * std.time.ns_per_s);
    var start_ns = types.monotonicNanos();
    var messages: u64 = 0;
    while (types.monotonicNanos() - start_ns < budget_ns) : (messages += 1) {
        _ = try sec.encodePayloadInto(&ctx, encoded_buf, input);
    }
    var elapsed_ns: i64 = types.monotonicNanos() - start_ns;
    var elapsed: f64 = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    std.debug.print("RESULT security-encode payload={d} key_bits={d} messages={d} rate={d:.0}/s bandwidth={d:.1} MiB/s\n", .{
        payload_size,
        key_bits,
        messages,
        @as(f64, @floatFromInt(messages)) / elapsed,
        @as(f64, @floatFromInt(messages * payload_size)) / elapsed / (1024.0 * 1024.0),
    });

    start_ns = types.monotonicNanos();
    messages = 0;
    while (types.monotonicNanos() - start_ns < budget_ns) : (messages += 1) {
        const enc = try sec.encodePayloadInto(&ctx, encoded_buf, input);
        _ = try sec.decodePayloadInto(&ctx, plain_buf, enc);
    }
    elapsed_ns = types.monotonicNanos() - start_ns;
    elapsed = @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    std.debug.print("RESULT security-roundtrip payload={d} key_bits={d} messages={d} rate={d:.0}/s bandwidth={d:.1} MiB/s\n", .{
        payload_size,
        key_bits,
        messages,
        @as(f64, @floatFromInt(messages)) / elapsed,
        @as(f64, @floatFromInt(messages * payload_size)) / elapsed / (1024.0 * 1024.0),
    });
}

fn matchedCount(writer: *ddsz.dds.participant.LocalWriter) usize {
    writer.participant.mutex.lock();
    defer writer.participant.mutex.unlock();
    return writer.matched.items.len;
}

fn waitForMatch(writer: *ddsz.dds.participant.LocalWriter, reader: *ddsz.dds.participant.LocalReader, timeout_ms: u64) !void {
    const deadline = types.monotonicNanos() + @as(i64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        if (matchedCount(writer) > 0 and reader.matchedCount() > 0) return;
        ddsz.transport.sleepMs(1);
    }
    return error.MatchTimeout;
}

fn throughput(
    gpa: std.mem.Allocator,
    domain: u32,
    seconds: u64,
    payload_size: usize,
    batch_size: usize,
    reliable: bool,
    use_tcp: bool,
) !void {
    printMode();
    var p1_config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "bench-tx",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .receive_buffer_bytes = 32 * 1024 * 1024,
        .fragment_size = bench_fragment_size,
        .max_datagram_bytes = bench_max_datagram,
    };
    applyLocalIpc(&p1_config);
    if (use_tcp) {
        p1_config.interface_ip = .{ 127, 0, 0, 1 };
        p1_config.tcp_port = 0;
        p1_config.tcp_only = true;
    }
    var p1 = try ddsz.Participant.init(gpa, p1_config);
    defer p1.deinit();
    const tcp_peers = [_]ddsz.transport.Address{
        ddsz.transport.Address.tcpV4(.{ 127, 0, 0, 1 }, p1.tcp.?.listen_port),
    };
    var p2_config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "bench-rx",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .receive_buffer_bytes = 32 * 1024 * 1024,
        .fragment_size = bench_fragment_size,
        .max_datagram_bytes = bench_max_datagram,
    };
    applyLocalIpc(&p2_config);
    if (use_tcp) {
        p2_config.interface_ip = .{ 127, 0, 0, 1 };
        p2_config.tcp_port = 0;
        p2_config.tcp_only = true;
        p2_config.initial_peers = &tcp_peers;
    }
    var p2 = try ddsz.Participant.init(gpa, p2_config);
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    const writer = try p1.createWriter("ddsz/bench/throughput", "BenchSample", .{
        .qos = .{
            .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
            .history = .{ .kind = .keep_last, .depth = if (bench_reader_depth > 0) bench_reader_depth else if (reliable) 32768 else 1 },
        },
    });
    const reader = try p2.createReader("ddsz/bench/throughput", "BenchSample", .{
        .qos = .{
            .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
            .history = .{ .kind = .keep_last, .depth = if (bench_reader_depth > 0) bench_reader_depth else if (reliable) 32768 else 1 },
            .resource_limits = .{ .max_samples = 1_000_000, .max_instances = 1, .max_samples_per_instance = 1_000_000 },
        },
    });
    try waitForMatch(writer, reader, 5000);

    const size = @max(payload_size, 12);
    const batch = @max(batch_size, 1);
    const payloads = try gpa.alloc([]const u8, batch);
    defer gpa.free(payloads);
    const payload_buf = try gpa.alloc(u8, batch * size);
    defer gpa.free(payload_buf);
    for (payloads, 0..) |*entry, i| {
        const slice = payload_buf[i * size .. (i + 1) * size];
        @memset(slice, 0xab);
        // CDR_LE encapsulation header.
        slice[0] = 0;
        slice[1] = 1;
        slice[2] = 0;
        slice[3] = 0;
        entry.* = slice;
    }

    var seq: u32 = 0;
    var written: u64 = 0;
    var received: u64 = 0;

    // Warm up allocator, sockets and reader queue.
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        for (payloads) |payload| {
            std.mem.writeInt(u32, @constCast(payload[4..8]), seq, .little);
            seq +%= 1;
        }
        try writer.writeBatch(payloads);
        written += batch;
    }
    _ = reader.drainCount(gpa);
    written = 0;
    received = 0;

    const start = types.monotonicNanos();
    const deadline = start + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    var last_report = start;
    var last_written: u64 = 0;

    while (types.monotonicNanos() < deadline) {
        var burst: usize = 0;
        // Reliable writers apply backpressure; a smaller burst keeps the
        // measurement honest instead of overflowing the receiver's UDP buffer
        // and measuring retransmission recovery.
        const burst_samples: usize = if (reliable) 256 else 4096;
        while (burst < burst_samples / batch) : (burst += 1) {
            for (payloads) |payload| {
                std.mem.writeInt(u32, @constCast(payload[4..8]), seq, .little);
                seq +%= 1;
            }
            try writer.writeBatch(payloads);
            written += batch;
            received += reader.drainCount(gpa);
        }

        const now = types.monotonicNanos();
        if (now - last_report >= std.time.ns_per_s) {
            const dt = @as(f64, @floatFromInt(now - last_report)) / @as(f64, std.time.ns_per_s);
            const dw = @as(f64, @floatFromInt(written - last_written));
            std.debug.print("throughput {d:.0} samples/s ({d:.1} MiB/s) written={d} received={d} matched={d} endpoints={d}\n", .{
                dw / dt,
                (dw * @as(f64, @floatFromInt(size))) / dt / (1024.0 * 1024.0),
                written,
                received,
                matchedCount(writer),
                p2.remoteEndpointCount(),
            });
            last_report = now;
            last_written = written;
        }
    }
    if (reliable) {
        // The timed loop can end with samples still in flight; wait for the
        // reader to acknowledge and drain them before reporting loss.
        _ = writer.waitForAcknowledgments(5000) catch false;
        const drain_deadline = types.monotonicNanos() + 2 * std.time.ns_per_s;
        while (received < written and types.monotonicNanos() < drain_deadline) {
            received += reader.drainCount(gpa);
            if (received < written) ddsz.transport.sleepMs(1);
        }
    }
    received += reader.drainCount(gpa);
    const elapsed = @as(f64, @floatFromInt(types.monotonicNanos() - start)) / @as(f64, std.time.ns_per_s);
    const rate = @as(f64, @floatFromInt(written)) / elapsed;
    const bandwidth = rate * @as(f64, @floatFromInt(size)) / (1024.0 * 1024.0);
    std.debug.print("RESULT throughput payload={d} written={d} received={d} lost={d} elapsed={d:.3}s rate={d:.0} samples/s bandwidth={d:.1} MiB/s\n", .{
        size,
        written,
        received,
        written -| received,
        elapsed,
        rate,
        bandwidth,
    });
}

/// Single-threaded throughput: both participants are driven by `step(0)` from
/// the caller, so the local bus is polled on every iteration. `batch_writes`
/// selects `writeBatch`; otherwise each sample uses a single `write` call.
fn throughputStepped(
    gpa: std.mem.Allocator,
    domain: u32,
    seconds: u64,
    payload_size: usize,
    batch_size: usize,
    reliable: bool,
    batch_writes: bool,
) !void {
    printMode();
    const size = @max(payload_size, 12);
    const batch = @max(batch_size, 1);
    // Size the IPC ring from the payload so the run does not fall back to UDP
    // just because the QoS history depth is small. The 4 KiB floor matches the
    // local bus block size; payloads above it still fall back unless the
    // writer advertises a larger type_max_size.
    const block_bytes: u64 = @max(@as(u64, 4096), @as(u64, size) + 56 + 256);
    const ipc_depth: u32 = @intCast(std.math.clamp(
        @as(u64, 256) * 1024 * 1024 / block_bytes,
        64,
        32768,
    ));
    const writer_depth: i32 = if (bench_local_ipc) @intCast(ipc_depth) else if (reliable) 32768 else 1;

    var p1_config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "bench-stx",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
        .receive_buffer_bytes = 32 * 1024 * 1024,
        .fragment_size = bench_fragment_size,
        .max_datagram_bytes = bench_max_datagram,
    };
    applyLocalIpc(&p1_config);
    var p2_config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "bench-srx",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
        .receive_buffer_bytes = 32 * 1024 * 1024,
        .fragment_size = bench_fragment_size,
        .max_datagram_bytes = bench_max_datagram,
    };
    applyLocalIpc(&p2_config);
    var p1 = try ddsz.Participant.init(gpa, p1_config);
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(gpa, p2_config);
    defer p2.deinit();

    const writer = try p1.createWriter("ddsz/bench/stepped", "BenchSample", .{
        .qos = .{
            .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
            .history = .{ .kind = .keep_last, .depth = writer_depth },
        },
    });
    const reader = try p2.createReader("ddsz/bench/stepped", "BenchSample", .{
        .qos = .{
            .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
            .history = .{ .kind = .keep_last, .depth = writer_depth },
            .resource_limits = .{ .max_samples = 1_000_000, .max_instances = 1, .max_samples_per_instance = 1_000_000 },
        },
    });

    const match_deadline = types.monotonicNanos() + 15 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (matchedCount(writer) > 0 and reader.matchedCount() > 0) break;
    }
    if (matchedCount(writer) == 0 or reader.matchedCount() == 0) return error.MatchTimeout;

    const payloads = try gpa.alloc([]const u8, batch);
    defer gpa.free(payloads);
    const payload_buf = try gpa.alloc(u8, batch * size);
    defer gpa.free(payload_buf);
    for (payloads, 0..) |*entry, i| {
        const slice = payload_buf[i * size .. (i + 1) * size];
        @memset(slice, 0xab);
        slice[0] = 0;
        slice[1] = 1;
        slice[2] = 0;
        slice[3] = 0;
        entry.* = slice;
    }

    var seq: u32 = 0;
    var written: u64 = 0;
    var received: u64 = 0;

    var warmup: usize = 0;
    while (warmup < 64) : (warmup += 1) {
        for (payloads) |payload| {
            std.mem.writeInt(u32, @constCast(payload[4..8]), seq, .little);
            seq +%= 1;
        }
        if (batch_writes) {
            try writer.writeBatch(payloads);
        } else {
            for (payloads) |payload| try writer.write(payload);
        }
        written += batch;
        try p2.step(0);
        received += reader.drainCount(gpa);
    }
    written = 0;
    received = 0;

    const start = types.monotonicNanos();
    const deadline = start + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    var step_rounds: usize = 0;
    while (types.monotonicNanos() < deadline) {
        for (payloads) |payload| {
            std.mem.writeInt(u32, @constCast(payload[4..8]), seq, .little);
            seq +%= 1;
        }
        if (batch_writes) {
            try writer.writeBatch(payloads);
        } else {
            for (payloads) |payload| try writer.write(payload);
        }
        written += batch;
        try p2.step(0);
        received += reader.drainCount(gpa);
        step_rounds += 1;
        // Service writer timers/discovery without polling its user socket on
        // every round; receive-side latency is not under test here.
        if ((step_rounds & 0x3F) == 0) try p1.step(0);
    }
    received += reader.drainCount(gpa);
    const elapsed = @as(f64, @floatFromInt(types.monotonicNanos() - start)) / std.time.ns_per_s;
    const rate = @as(f64, @floatFromInt(written)) / elapsed;
    const bandwidth = rate * @as(f64, @floatFromInt(size)) / (1024.0 * 1024.0);
    std.debug.print("RESULT throughput-stepped payload={d} written={d} received={d} lost={d} elapsed={d:.3}s rate={d:.0} samples/s bandwidth={d:.1} MiB/s\n", .{
        size,
        written,
        received,
        written -| received,
        elapsed,
        rate,
        bandwidth,
    });
    if (p1.local_bus) |bus| {
        std.debug.print("local ipc published={d} received={d}\n", .{
            bus.published,
            if (p2.local_bus) |rx| rx.received else 0,
        });
    }
}

/// Single-threaded zero-copy send throughput: the payload is written into a
/// shared-memory loan and published without an extra copy.
fn throughputLoan(
    gpa: std.mem.Allocator,
    domain: u32,
    seconds: u64,
    payload_size: usize,
    batch_size: usize,
) !void {
    printMode();
    const size = @max(payload_size, 12);
    const batch = @max(batch_size, 1);
    var p1_config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "bench-ltx",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
        .receive_buffer_bytes = 32 * 1024 * 1024,
        .fragment_size = bench_fragment_size,
        .max_datagram_bytes = bench_max_datagram,
    };
    applyLocalIpc(&p1_config);
    var p2_config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "bench-lrx",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
        .receive_buffer_bytes = 32 * 1024 * 1024,
        .fragment_size = bench_fragment_size,
        .max_datagram_bytes = bench_max_datagram,
    };
    applyLocalIpc(&p2_config);
    var p1 = try ddsz.Participant.init(gpa, p1_config);
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(gpa, p2_config);
    defer p2.deinit();

    // Size the IPC ring from the payload so a 32-sample burst fits.
    const block_bytes: u64 = @max(@as(u64, 4096), @as(u64, size) + 56 + 256);
    const ipc_depth: u32 = @intCast(std.math.clamp(
        @as(u64, 256) * 1024 * 1024 / block_bytes,
        64,
        32768,
    ));
    const writer_depth: i32 = if (bench_local_ipc) @intCast(ipc_depth) else 1;
    const writer = try p1.createWriter("ddsz/bench/loan", "BenchSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .history = .{ .kind = .keep_last, .depth = writer_depth },
        },
    });
    const reader = try p2.createReader("ddsz/bench/loan", "BenchSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .history = .{ .kind = .keep_last, .depth = writer_depth },
            .resource_limits = .{ .max_samples = 1_000_000, .max_instances = 1, .max_samples_per_instance = 1_000_000 },
        },
    });
    const match_deadline = types.monotonicNanos() + 15 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(5);
        try p2.step(5);
        if (matchedCount(writer) > 0 and reader.matchedCount() > 0) break;
    }
    if (matchedCount(writer) == 0 or reader.matchedCount() == 0) return error.MatchTimeout;

    var seq: u32 = 0;
    var written: u64 = 0;
    var received: u64 = 0;
    var warmup: usize = 0;
    while (warmup < 64) : (warmup += 1) {
        var i: usize = 0;
        while (i < batch) : (i += 1) {
            var loan = try writer.loan(&.{}, size);
            std.mem.writeInt(u32, @constCast(loan.payload[4..8]), seq, .little);
            seq +%= 1;
            try loan.publish(size);
            written += 1;
        }
        try p2.step(0);
        received += reader.drainCount(gpa);
    }
    written = 0;
    received = 0;

    const start = types.monotonicNanos();
    const deadline = start + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    var step_rounds: usize = 0;
    while (types.monotonicNanos() < deadline) {
        var i: usize = 0;
        while (i < batch) : (i += 1) {
            var loan = try writer.loan(&.{}, size);
            std.mem.writeInt(u32, @constCast(loan.payload[4..8]), seq, .little);
            seq +%= 1;
            try loan.publish(size);
            written += 1;
        }
        try p2.step(0);
        received += reader.drainCount(gpa);
        step_rounds += 1;
        if ((step_rounds & 0x3F) == 0) try p1.step(0);
    }
    received += reader.drainCount(gpa);
    const elapsed = @as(f64, @floatFromInt(types.monotonicNanos() - start)) / std.time.ns_per_s;
    const rate = @as(f64, @floatFromInt(written)) / elapsed;
    const bandwidth = rate * @as(f64, @floatFromInt(size)) / (1024.0 * 1024.0);
    std.debug.print("RESULT throughput-loan payload={d} written={d} received={d} lost={d} elapsed={d:.3}s rate={d:.0} samples/s bandwidth={d:.1} MiB/s\n", .{
        size,
        written,
        received,
        written -| received,
        elapsed,
        rate,
        bandwidth,
    });
    if (p1.local_bus) |bus| {
        std.debug.print("local ipc published={d} received={d}\n", .{
            bus.published,
            if (p2.local_bus) |rx| rx.received else 0,
        });
    }
}

fn latency(gpa: std.mem.Allocator, domain: u32, samples: u64) !void {
    printMode();
    var p1_config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "bench-ping",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
    };
    applyLocalIpc(&p1_config);
    var p1 = try ddsz.Participant.init(gpa, p1_config);
    defer p1.deinit();
    var p2_config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "bench-pong",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
    };
    applyLocalIpc(&p2_config);
    var p2 = try ddsz.Participant.init(gpa, p2_config);
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    const ping_writer = try p1.createWriter("ddsz/bench/ping", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const ping_reader = try p2.createReader("ddsz/bench/ping", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const pong_writer = try p2.createWriter("ddsz/bench/pong", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const pong_reader = try p1.createReader("ddsz/bench/pong", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try waitForMatch(ping_writer, ping_reader, 5000);
    try waitForMatch(pong_writer, pong_reader, 5000);
    // Give the writers' periodic tick a chance to discover the readers'
    // shared-memory wake registrations before the measured loop starts.
    if (bench_local_ipc) ddsz.transport.sleepMs(150);

    var payload: [12]u8 = undefined;
    payload[0] = 0;
    payload[1] = 1;
    payload[2] = 0;
    payload[3] = 0;

    const rtts = try gpa.alloc(u64, @intCast(samples));
    defer gpa.free(rtts);

    var n: usize = 0;
    while (n < samples) : (n += 1) {
        const t0 = types.monotonicNanos();
        std.mem.writeInt(u64, payload[4..12], @bitCast(t0), .little);
        try ping_writer.write(&payload);

        var ping_sample: ?ddsz.dds.participant.ReceivedSample = null;
        const ping_deadline = t0 + 2 * std.time.ns_per_s;
        var ping_spins: u32 = 0;
        while (ping_sample == null) {
            ping_sample = ping_reader.take(gpa);
            if (ping_sample != null) break;
            ping_spins +%= 1;
            if ((ping_spins & 0xFF) == 0 and types.monotonicNanos() >= ping_deadline) break;
            std.atomic.spinLoopHint();
        }
        if (ping_sample == null) return error.Timeout;
        gpa.free(ping_sample.?.payload);

        try pong_writer.write(&payload);

        var pong_sample: ?ddsz.dds.participant.ReceivedSample = null;
        const pong_deadline = t0 + 2 * std.time.ns_per_s;
        var pong_spins: u32 = 0;
        while (pong_sample == null) {
            pong_sample = pong_reader.take(gpa);
            if (pong_sample != null) break;
            pong_spins +%= 1;
            if ((pong_spins & 0xFF) == 0 and types.monotonicNanos() >= pong_deadline) break;
            std.atomic.spinLoopHint();
        }
        if (pong_sample == null) return error.Timeout;
        gpa.free(pong_sample.?.payload);

        rtts[n] = @intCast(types.monotonicNanos() - t0);
    }

    std.mem.sort(u64, rtts, {}, std.sort.asc(u64));
    var sum: u64 = 0;
    for (rtts) |rtt| sum += rtt;
    const p50 = rtts[rtts.len / 2];
    const p99 = rtts[(rtts.len * 99) / 100];
    std.debug.print("RESULT latency samples={d} min={d:.2}us mean={d:.2}us p50={d:.2}us p99={d:.2}us max={d:.2}us\n", .{
        samples,
        @as(f64, @floatFromInt(rtts[0])) / 1000.0,
        @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(samples)) / 1000.0,
        @as(f64, @floatFromInt(p50)) / 1000.0,
        @as(f64, @floatFromInt(p99)) / 1000.0,
        @as(f64, @floatFromInt(rtts[rtts.len - 1])) / 1000.0,
    });
    if (p1.local_bus) |bus| {
        std.debug.print("local ipc published={d} received={d}\n", .{
            bus.published,
            if (p2.local_bus) |rx| rx.received else 0,
        });
    }
}

fn latencySync(gpa: std.mem.Allocator, domain: u32, samples: u64) !void {
    printMode();
    var p1_config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "bench-sping",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
    };
    applyLocalIpc(&p1_config);
    var p1 = try ddsz.Participant.init(gpa, p1_config);
    defer p1.deinit();
    var p2_config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "bench-spong",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
    };
    applyLocalIpc(&p2_config);
    var p2 = try ddsz.Participant.init(gpa, p2_config);
    defer p2.deinit();

    const ping_writer = try p1.createWriter("ddsz/bench/sping", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const ping_reader = try p2.createReader("ddsz/bench/sping", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const pong_writer = try p2.createWriter("ddsz/bench/spong", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const pong_reader = try p1.createReader("ddsz/bench/spong", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });

    const match_deadline = types.monotonicNanos() + 15 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try p1.step(1);
        try p2.step(1);
        if (matchedCount(ping_writer) > 0 and ping_reader.matchedCount() > 0 and
            matchedCount(pong_writer) > 0 and pong_reader.matchedCount() > 0) break;
    }

    var payload: [12]u8 = undefined;
    payload[0] = 0;
    payload[1] = 1;
    payload[2] = 0;
    payload[3] = 0;

    const rtts = try gpa.alloc(u64, @intCast(samples));
    defer gpa.free(rtts);

    var n: usize = 0;
    var ping_buf: [64]u8 = undefined;
    var pong_buf: [64]u8 = undefined;
    while (n < samples) : (n += 1) {
        const t0 = types.monotonicNanos();
        std.mem.writeInt(u64, payload[4..12], @bitCast(t0), .little);
        try ping_writer.write(&payload);

        var ping_sample: ?ddsz.dds.participant.ReceivedSample = null;
        while (ping_sample == null) {
            // Non-blocking poll keeps the single-threaded loop busy so the
            // packet is drained without paying a scheduler wakeup.
            try p2.step(0);
            ping_sample = ping_reader.takeInto(&ping_buf);
            if (types.monotonicNanos() - t0 > 2 * std.time.ns_per_s) return error.Timeout;
        }

        try pong_writer.write(&payload);
        var pong_sample: ?ddsz.dds.participant.ReceivedSample = null;
        while (pong_sample == null) {
            try p1.step(0);
            pong_sample = pong_reader.takeInto(&pong_buf);
            if (types.monotonicNanos() - t0 > 2 * std.time.ns_per_s) return error.Timeout;
        }
        rtts[n] = @intCast(types.monotonicNanos() - t0);
    }

    std.mem.sort(u64, rtts, {}, std.sort.asc(u64));
    var sum: u64 = 0;
    for (rtts) |rtt| sum += rtt;
    const p50 = rtts[rtts.len / 2];
    const p99 = rtts[(rtts.len * 99) / 100];
    std.debug.print("RESULT latency-sync samples={d} min={d:.2}us mean={d:.2}us p50={d:.2}us p99={d:.2}us max={d:.2}us\n", .{
        samples,
        @as(f64, @floatFromInt(rtts[0])) / 1000.0,
        @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(samples)) / 1000.0,
        @as(f64, @floatFromInt(p50)) / 1000.0,
        @as(f64, @floatFromInt(p99)) / 1000.0,
        @as(f64, @floatFromInt(rtts[rtts.len - 1])) / 1000.0,
    });
    if (p1.local_bus) |bus| {
        std.debug.print("local ipc published={d} received={d}\n", .{
            bus.published,
            if (p2.local_bus) |rx| rx.received else 0,
        });
    }
}

fn discovery(gpa: std.mem.Allocator, domain: u32) !void {
    const start = types.monotonicNanos();
    var p1 = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "bench-d1",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "bench-d2",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
    });
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    const writer = try p1.createWriter("ddsz/bench/discovery", "BenchSample", .{});
    const reader = try p2.createReader("ddsz/bench/discovery", "BenchSample", .{});
    const deadline = start + 10 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        if (p1.participantCount() > 0 and p2.participantCount() > 0 and
            matchedCount(writer) > 0 and reader.matchedCount() > 0)
        {
            const elapsed = @as(f64, @floatFromInt(types.monotonicNanos() - start)) / @as(f64, std.time.ns_per_ms);
            std.debug.print("RESULT discovery matched_ms={d:.1}\n", .{elapsed});
            return;
        }
        ddsz.transport.sleepMs(1);
    }
    return error.DiscoveryTimeout;
}

/// Same two-participant match measurement as `discovery`, but with the event
/// loop driven by the calling thread. Separates protocol convergence from
/// event-thread scheduling latency.
fn discoverySync(gpa: std.mem.Allocator, domain: u32) !void {
    const start = types.monotonicNanos();
    var p1 = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "bench-d1-sync",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "bench-d2-sync",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
    });
    defer p2.deinit();

    const writer = try p1.createWriter("ddsz/bench/discovery-sync", "BenchSample", .{});
    const reader = try p2.createReader("ddsz/bench/discovery-sync", "BenchSample", .{});
    const deadline = start + 10 * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        try p1.step(0);
        try p2.step(0);
        if (p1.participantCount() > 0 and p2.participantCount() > 0 and
            matchedCount(writer) > 0 and reader.matchedCount() > 0)
        {
            const elapsed = @as(f64, @floatFromInt(types.monotonicNanos() - start)) / @as(f64, std.time.ns_per_ms);
            std.debug.print("RESULT discovery-sync matched_ms={d:.3}\n", .{elapsed});
            return;
        }
    }
    return error.DiscoveryTimeout;
}

fn waitForWriterMatch(writer: *ddsz.dds.participant.LocalWriter, timeout_ms: u64) !void {
    const deadline = types.monotonicNanos() + @as(i64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        if (matchedCount(writer) > 0) return;
        ddsz.transport.sleepMs(1);
    }
    return error.MatchTimeout;
}

fn waitForReaderMatch(reader: *ddsz.dds.participant.LocalReader, timeout_ms: u64) !void {
    const deadline = types.monotonicNanos() + @as(i64, @intCast(timeout_ms)) * std.time.ns_per_ms;
    while (types.monotonicNanos() < deadline) {
        if (reader.matchedCount() > 0) return;
        ddsz.transport.sleepMs(1);
    }
    return error.MatchTimeout;
}

fn crossPub(gpa: std.mem.Allocator, domain: u32, seconds: u64, payload_size: usize, batch_size: usize, reliable: bool) !void {
    printMode();
    var config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "xpub",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .spin_us = 200,
        .fragment_size = bench_fragment_size,
        .max_datagram_bytes = bench_max_datagram,
    };
    applyLocalIpc(&config);
    var participant = try ddsz.Participant.init(gpa, config);
    defer participant.deinit();
    defer if (config.track_batch_routes) {
        const stats = participant.batchRoutingStats();
        std.debug.print(
            "batch route samples={d} shm={d} disabled={d} protected={d} no_route={d} short={d}\n",
            .{ stats.submitted, stats.shared_memory, stats.forReason(.disabled), stats.forReason(.protected), stats.forReason(.missing_route), stats.forReason(.short_write) },
        );
        if (participant.local_bus) |bus| {
            const memory = bus.memoryStats();
            std.debug.print("shm mapped={d} peak={d} limit={d} retired={d}\n", .{
                memory.mapped_bytes, memory.peak_bytes, memory.limit, memory.retired_generations,
            });
        }
    };
    try participant.start();
    defer participant.stop();

    const size = @max(payload_size, 12);
    const batch = @max(batch_size, 1);
    // Size the IPC ring from the payload so a burst fits without dropping.
    const block_bytes: u64 = @max(@as(u64, 4096), @as(u64, size) + 56 + 256);
    const ipc_depth: u32 = @intCast(std.math.clamp(
        @as(u64, 256) * 1024 * 1024 / block_bytes,
        64,
        32768,
    ));
    const writer_depth: i32 = if (bench_local_ipc) @intCast(ipc_depth) else if (reliable) 32768 else 1;
    const writer = try participant.createWriter("ddsz/bench/xproc", "BenchSample", .{
        .qos = .{
            .reliability = .{
                .kind = if (reliable) .reliable else .best_effort,
                // The subscriber applies backpressure while it repairs lost
                // datagrams; give a bulk transfer room to breathe instead of
                // failing the whole run on one transient stall.
                .max_blocking_time = types.Duration.fromMillis(if (reliable) 1000 else 100),
            },
            .history = .{ .kind = .keep_last, .depth = writer_depth },
        },
    });
    try waitForWriterMatch(writer, 15000);
    const payloads = try gpa.alloc([]const u8, batch);
    defer gpa.free(payloads);
    const payload_buf = try gpa.alloc(u8, batch * size);
    defer gpa.free(payload_buf);
    for (payloads, 0..) |*entry, i| {
        const slice = payload_buf[i * size .. (i + 1) * size];
        @memset(slice, 0xab);
        slice[0] = 0;
        slice[1] = 1;
        slice[2] = 0;
        slice[3] = 0;
        entry.* = slice;
    }

    var seq: u32 = 0;
    var written: u64 = 0;
    const start = types.monotonicNanos();
    const deadline = start + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        if (bench_loan_publish) {
            var i: usize = 0;
            while (i < batch) : (i += 1) {
                // Pace on free blocks so the run stays on the shared-memory
                // zero-copy path instead of falling back to UDP when the ring
                // is full; this measures the consumer-sustained rate.
                var loan = writer.participant.tryLoan(writer, &.{}, size) orelse {
                    std.atomic.spinLoopHint();
                    continue;
                };
                if (bench_serialize) {
                    fillPayload(loan.payload, 0xab);
                    loan.payload[0] = 0;
                    loan.payload[1] = 1;
                    loan.payload[2] = 0;
                    loan.payload[3] = 0;
                }
                std.mem.writeInt(u32, @constCast(loan.payload[4..8]), seq, .little);
                seq +%= 1;
                try loan.publish(size);
                written += 1;
            }
        } else {
            for (payloads) |payload| {
                std.mem.writeInt(u32, @constCast(payload[4..8]), seq, .little);
                seq +%= 1;
            }
            try writer.writeBatch(payloads);
            written += batch;
        }
    }
    const elapsed = @as(f64, @floatFromInt(types.monotonicNanos() - start)) / @as(f64, std.time.ns_per_s);
    std.debug.print("PUB written={d} elapsed={d:.3}s rate={d:.0}/s bandwidth={d:.1} MiB/s\n", .{
        written,
        elapsed,
        @as(f64, @floatFromInt(written)) / elapsed,
        @as(f64, @floatFromInt(written * size)) / elapsed / (1024.0 * 1024.0),
    });
    if (reliable) {
        // Stay alive until every sample is acknowledged; otherwise the
        // publisher exits while the subscriber still needs retransmissions.
        const acked = writer.waitForAcknowledgments(5000) catch false;
        std.debug.print("PUB acked={}\n", .{acked});
    }
}

fn crossSub(gpa: std.mem.Allocator, domain: u32, seconds: u64, reliable: bool) !void {
    printMode();
    var config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "xsub",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .receive_buffer_bytes = 32 * 1024 * 1024,
        .spin_us = 200,
        .fragment_size = bench_fragment_size,
        .max_datagram_bytes = bench_max_datagram,
    };
    applyLocalIpc(&config);
    var participant = try ddsz.Participant.init(gpa, config);
    defer participant.deinit();
    if (!bench_spin_step) try participant.start();
    defer if (!bench_spin_step) participant.stop();

    const reader = try participant.createReader("ddsz/bench/xproc", "BenchSample", .{
        .qos = .{
            .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
            .history = .{ .kind = .keep_last, .depth = if (bench_reader_depth > 0) bench_reader_depth else if (reliable) 32768 else 1 },
            .resource_limits = .{ .max_samples = 1_000_000, .max_instances = 1, .max_samples_per_instance = 1_000_000 },
        },
    });
    if (bench_spin_step) {
        const match_deadline = types.monotonicNanos() + 15 * std.time.ns_per_s;
        while (types.monotonicNanos() < match_deadline) {
            try participant.step(0);
            if (reader.matchedCount() > 0) break;
        }
        if (reader.matchedCount() == 0) return error.MatchTimeout;
    } else {
        try waitForReaderMatch(reader, 15000);
    }

    var received: u64 = 0;
    var lost: u64 = 0;
    var late: u64 = 0;
    var wrong: u64 = 0;
    var expected_tail: ?[]u8 = null;
    defer if (expected_tail) |buf| gpa.free(buf);
    var take_buf: ?[]u8 = null;
    defer if (take_buf) |buf| gpa.free(buf);
    const start = types.monotonicNanos();
    const deadline = start + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    var step_ticks: u32 = 0;
    while (types.monotonicNanos() < deadline) : (step_ticks +%= 1) {
        // The validated/borrowed take paths poll the shared subscription and
        // user sockets themselves. The queue-drain paths still need a
        // periodic step to deliver into the reader queue.
        if (bench_spin_step and !bench_validate and !bench_borrow and
            (step_ticks & 0x3F) == 0) try participant.step(0);
        if (bench_validate) {
            // Single-threaded readers use the direct take path so the
            // throughput check measures the transport rather than per-call
            // loan storage.
            if (bench_spin_step and !bench_loan_take) {
                if (bench_borrow) {
                    var borrowed_opt = reader.takeBorrowed();
                    if (borrowed_opt) |*borrowed| {
                        received += 1;
                        const payload = borrowed.payload;
                        if (payload.len < 8) {
                            wrong += 1;
                            borrowed.release();
                            continue;
                        }
                        if (expected_tail == null) {
                            const buf = gpa.alloc(u8, payload.len) catch {
                                wrong += 1;
                                borrowed.release();
                                continue;
                            };
                            @memset(buf, 0xab);
                            expected_tail = buf;
                        }
                        const expected = expected_tail.?;
                        if (payload.len != expected.len or
                            !payloadEql(payload[0..4], &[_]u8{ 0, 1, 0, 0 }) or
                            !payloadEql(payload[8..], expected[8..]))
                        {
                            wrong += 1;
                        }
                        borrowed.release();
                        continue;
                    }
                    std.atomic.spinLoopHint();
                    continue;
                }
                const vbuf = take_buf orelse blk: {
                    const buf = gpa.alloc(u8, bench_local_ipc_max_payload) catch {
                        std.atomic.spinLoopHint();
                        continue;
                    };
                    take_buf = buf;
                    break :blk buf;
                };
                const sample = reader.takeInto(vbuf) orelse {
                    std.atomic.spinLoopHint();
                    continue;
                };
                received += 1;
                if (sample.payload.len < 8) {
                    wrong += 1;
                    continue;
                }
                if (expected_tail == null) {
                    const buf = gpa.alloc(u8, sample.payload.len) catch {
                        wrong += 1;
                        continue;
                    };
                    @memset(buf, 0xab);
                    expected_tail = buf;
                }
                const expected = expected_tail.?;
                if (sample.payload.len != expected.len or
                    !payloadEql(sample.payload[0..4], &[_]u8{ 0, 1, 0, 0 }) or
                    !payloadEql(sample.payload[8..], expected[8..]))
                {
                    wrong += 1;
                }
                continue;
            }
            var loan = reader.takeLoan(gpa, 64) catch {
                std.atomic.spinLoopHint();
                continue;
            };
            defer loan.deinit(gpa);
            for (loan.samples) |sample| {
                received += 1;
                if (sample.payload.len < 8) {
                    wrong += 1;
                    continue;
                }
                if (expected_tail == null) {
                    const buf = gpa.alloc(u8, sample.payload.len) catch {
                        wrong += 1;
                        continue;
                    };
                    @memset(buf, 0xab);
                    expected_tail = buf;
                }
                const expected = expected_tail.?;
                if (sample.payload.len != expected.len or
                    !payloadEql(sample.payload[0..4], &[_]u8{ 0, 1, 0, 0 }) or
                    !payloadEql(sample.payload[8..], expected[8..]))
                {
                    wrong += 1;
                }
            }
            if (loan.samples.len == 0) std.atomic.spinLoopHint();
            continue;
        }
        if (bench_drain_count) {
            const count = reader.drainCount(gpa);
            received += count;
            if (count == 0) std.atomic.spinLoopHint();
            continue;
        }
        // crossPub writes a CDR_LE encapsulation header first, so the
        // benchmark sequence number starts at byte 4.
        const stats = reader.drainSeqStats(gpa, 4);
        received += stats.count;
        lost += stats.lost;
        late += stats.late;
        if (stats.count == 0) ddsz.transport.sleepMs(1);
    }
    const elapsed = @as(f64, @floatFromInt(types.monotonicNanos() - start)) / @as(f64, std.time.ns_per_s);
    std.debug.print("SUB received={d} lost={d} late={d} wrong={d} elapsed={d:.3}s rate={d:.0}/s\n", .{
        received,
        lost,
        late,
        wrong,
        elapsed,
        @as(f64, @floatFromInt(received)) / elapsed,
    });
}

fn crossPong(gpa: std.mem.Allocator, domain: u32, seconds: u64) !void {
    printMode();
    var config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "xpong",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .spin_us = 200,
    };
    applyLocalIpc(&config);
    var participant = try ddsz.Participant.init(gpa, config);
    defer participant.deinit();
    if (!bench_spin_step) try participant.start();
    defer if (!bench_spin_step) participant.stop();

    const ping_reader = try participant.createReader("ddsz/bench/xping", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const pong_writer = try participant.createWriter("ddsz/bench/xpong", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    if (bench_spin_step) {
        const match_deadline = types.monotonicNanos() + 15 * std.time.ns_per_s;
        while (types.monotonicNanos() < match_deadline) {
            try participant.step(0);
            if (ping_reader.matchedCount() > 0 and matchedCount(pong_writer) > 0) break;
        }
        if (ping_reader.matchedCount() == 0 or matchedCount(pong_writer) == 0) return error.MatchTimeout;
    } else {
        try waitForReaderMatch(ping_reader, 15000);
        try waitForWriterMatch(pong_writer, 15000);
    }

    const deadline = types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    var idle_spins: u32 = 0;
    const buf = try gpa.alloc(u8, bench_ping_size);
    defer gpa.free(buf);
    // The reference harness validates every received ping against a pattern
    // buffer; do the same so both sides pay comparable validation cost.
    const expected = try gpa.alloc(u8, bench_ping_size);
    defer gpa.free(expected);
    @memset(expected, 0xab);
    while (true) {
        if (bench_borrow) {
            var borrowed_opt = ping_reader.takeBorrowed();
            if (borrowed_opt) |*borrowed| {
                idle_spins = 0;
                const payload = borrowed.payload;
                const sample_len = payload.len;
                if (!validPingPayload(payload, expected)) {
                    borrowed.release();
                    return error.PayloadMismatch;
                }
                if (bench_loan_publish) {
                    var out = pong_writer.loan(&.{}, sample_len) catch {
                        borrowed.release();
                        continue;
                    };
                    copyPayload(out.payload, payload);
                    // Return the ping block before publishing the reply, as in
                    // the loan path.
                    borrowed.release();
                    out.publish(sample_len) catch {};
                } else {
                    pong_writer.write(payload) catch {};
                    borrowed.release();
                }
                continue;
            }
            idle_spins +%= 1;
            if ((idle_spins & 0xFF) == 0 and types.monotonicNanos() >= deadline) break;
            std.atomic.spinLoopHint();
            continue;
        }
        if (bench_loan_take) {
            var loan = ping_reader.takeLoan(gpa, 1) catch {
                idle_spins +%= 1;
                if ((idle_spins & 0xFF) == 0 and types.monotonicNanos() >= deadline) break;
                std.atomic.spinLoopHint();
                continue;
            };
            if (loan.samples.len == 0) {
                loan.deinit(gpa);
                idle_spins +%= 1;
                if ((idle_spins & 0xFF) == 0 and types.monotonicNanos() >= deadline) break;
                std.atomic.spinLoopHint();
                continue;
            }
            idle_spins = 0;
            const sample = loan.samples[0];
            const sample_len = sample.payload.len;
            if (!validPingPayload(sample.payload, expected)) {
                loan.deinit(gpa);
                return error.PayloadMismatch;
            }
            if (bench_loan_publish) {
                var out = pong_writer.loan(&.{}, sample_len) catch {
                    loan.deinit(gpa);
                    continue;
                };
                copyPayload(out.payload, sample.payload);
                // Return the ping block before publishing the reply: a
                // single-block direct topic cannot accept the next ping until
                // this sample is released, and the ping sends it as soon as
                // the reply arrives.
                loan.deinit(gpa);
                out.publish(sample_len) catch {};
            } else {
                pong_writer.write(sample.payload) catch {};
                loan.deinit(gpa);
            }
            continue;
        }
        const sample = ping_reader.takeInto(buf) orelse {
            idle_spins +%= 1;
            // Avoid a clock syscall per spin; it dominates the process.
            if ((idle_spins & 0xFF) == 0 and types.monotonicNanos() >= deadline) break;
            std.atomic.spinLoopHint();
            continue;
        };
        idle_spins = 0;
        if (!validPingPayload(sample.payload, expected)) return error.PayloadMismatch;
        pong_writer.write(sample.payload) catch {};
    }
    if (participant.local_bus) |bus| {
        std.debug.print("local ipc published={d} received={d}\n", .{ bus.published, bus.received });
    }
}

fn crossPongWait(gpa: std.mem.Allocator, domain: u32, seconds: u64) !void {
    var participant = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "xpong-wait",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .spin_us = 200,
        .app_thread_data_poll = true,
    });
    defer participant.deinit();
    try participant.start();
    defer participant.stop();

    const ping_reader = try participant.createReader("ddsz/bench/xping", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const pong_writer = try participant.createWriter("ddsz/bench/xpong", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try waitForReaderMatch(ping_reader, 15000);
    try waitForWriterMatch(pong_writer, 15000);

    const deadline = types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    var buf: [64]u8 = undefined;
    while (true) {
        if (!ping_reader.waitForData(100)) {
            if (types.monotonicNanos() >= deadline) break;
            continue;
        }
        const sample = ping_reader.takeInto(&buf) orelse continue;
        pong_writer.write(sample.payload) catch {};
    }
}

fn crossPingWait(gpa: std.mem.Allocator, domain: u32, samples: u64) !void {
    var participant = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "xping-wait",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .spin_us = 200,
        .app_thread_data_poll = true,
    });
    defer participant.deinit();
    try participant.start();
    defer participant.stop();

    const ping_writer = try participant.createWriter("ddsz/bench/xping", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const pong_reader = try participant.createReader("ddsz/bench/xpong", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    try waitForWriterMatch(ping_writer, 15000);
    try waitForReaderMatch(pong_reader, 5000);

    var payload: [12]u8 = undefined;
    payload[0] = 0;
    payload[1] = 1;
    payload[2] = 0;
    payload[3] = 0;

    const rtts = try gpa.alloc(u64, @intCast(samples));
    defer gpa.free(rtts);

    var n: usize = 0;
    var pong_buf: [64]u8 = undefined;
    const overall_deadline = types.monotonicNanos() + 30 * std.time.ns_per_s;
    while (n < samples) : (n += 1) {
        const t0 = types.monotonicNanos();
        std.mem.writeInt(u64, payload[4..12], @bitCast(t0), .little);
        try ping_writer.write(&payload);
        var got = false;
        while (types.monotonicNanos() < overall_deadline) {
            if (!pong_reader.waitForData(100)) continue;
            if (pong_reader.takeInto(&pong_buf) != null) {
                got = true;
                break;
            }
        }
        if (!got) break;
        rtts[n] = @intCast(types.monotonicNanos() - t0);
    }
    if (n == 0) return;
    const measured = rtts[0..n];
    std.mem.sort(u64, measured, {}, std.sort.asc(u64));
    var total: u64 = 0;
    for (measured) |rtt| total += rtt;
    const us = struct {
        fn f(value: u64) f64 {
            return @as(f64, @floatFromInt(value)) / 1000.0;
        }
    };
    std.debug.print("RESULT xping-wait samples={d} min={d:.2}us mean={d:.2}us p50={d:.2}us p99={d:.2}us max={d:.2}us\n", .{
        n,
        us.f(measured[0]),
        us.f(total / n),
        us.f(measured[n / 2]),
        us.f(measured[(n * 99) / 100]),
        us.f(measured[n - 1]),
    });
}

/// Subscriber side of the acknowledged-write benchmark: receives reliable
/// samples and lets the reader endpoint send its ACKNACKs.
fn crossAckSub(gpa: std.mem.Allocator, domain: u32, seconds: u64, ack_interval_us: u64) !void {
    var participant = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "xack-sub",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .spin_us = 20,
        .ack_interval_us = ack_interval_us,
    });
    defer participant.deinit();
    try participant.start();
    defer participant.stop();

    const reader = try participant.createReader("ddsz/bench/ack", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .reliable } },
    });
    try waitForReaderMatch(reader, 15000);

    var count: u64 = 0;
    var buf: [64]u8 = undefined;
    const deadline = types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    while (types.monotonicNanos() < deadline) {
        if (!reader.waitForData(100)) continue;
        while (reader.takeInto(&buf) != null) count += 1;
    }
    std.debug.print("SUB received={d}\n", .{count});
}

/// Publisher side: one write followed by `waitForAcknowledgments`, measuring
/// how long the writer waits for the reader's ACK.
fn crossAckPub(gpa: std.mem.Allocator, domain: u32, samples: u64, ack_interval_us: u64) !void {
    var participant = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "xack-pub",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .spin_us = 200,
        .ack_interval_us = ack_interval_us,
    });
    defer participant.deinit();
    try participant.start();
    defer participant.stop();

    const writer = try participant.createWriter("ddsz/bench/ack", "BenchPing", .{
        .qos = .{
            .reliability = .{ .kind = .reliable },
            .history = .{ .kind = .keep_last, .depth = 16 },
        },
    });
    try waitForWriterMatch(writer, 15000);

    const rtts = try gpa.alloc(u64, @intCast(samples));
    defer gpa.free(rtts);

    var payload: [12]u8 = undefined;
    payload[0] = 0;
    payload[1] = 1;
    payload[2] = 0;
    payload[3] = 0;
    for (rtts, 0..) |*slot, i| {
        std.mem.writeInt(u64, payload[4..12], @intCast(i), .little);
        const t0 = types.monotonicNanos();
        try writer.write(&payload);
        if (!(try writer.waitForAcknowledgments(2000))) return error.Timeout;
        slot.* = @intCast(types.monotonicNanos() - t0);
    }

    std.mem.sort(u64, rtts, {}, std.sort.asc(u64));
    var sum: u64 = 0;
    for (rtts) |rtt| sum += rtt;
    std.debug.print("RESULT ack ack_interval_us={d} samples={d} min={d:.2}us mean={d:.2}us p50={d:.2}us p99={d:.2}us max={d:.2}us\n", .{
        ack_interval_us,
        samples,
        @as(f64, @floatFromInt(rtts[0])) / 1000.0,
        @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(samples)) / 1000.0,
        @as(f64, @floatFromInt(rtts[rtts.len / 2])) / 1000.0,
        @as(f64, @floatFromInt(rtts[(rtts.len * 99) / 100])) / 1000.0,
        @as(f64, @floatFromInt(rtts[rtts.len - 1])) / 1000.0,
    });
}

fn crossPing(gpa: std.mem.Allocator, domain: u32, samples: u64) !void {
    printMode();
    var config = ddsz.ParticipantConfig{
        .domain_id = domain,
        .name = "xping",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .spin_us = 200,
    };
    applyLocalIpc(&config);
    var participant = try ddsz.Participant.init(gpa, config);
    defer participant.deinit();
    if (!bench_spin_step) try participant.start();
    defer if (!bench_spin_step) participant.stop();

    const ping_writer = try participant.createWriter("ddsz/bench/xping", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    const pong_reader = try participant.createReader("ddsz/bench/xpong", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = .best_effort } },
    });
    if (bench_spin_step) {
        const match_deadline = types.monotonicNanos() + 15 * std.time.ns_per_s;
        while (types.monotonicNanos() < match_deadline) {
            try participant.step(0);
            if (matchedCount(ping_writer) > 0 and pong_reader.matchedCount() > 0) break;
        }
        if (matchedCount(ping_writer) == 0 or pong_reader.matchedCount() == 0) return error.MatchTimeout;
    } else {
        try waitForWriterMatch(ping_writer, 15000);
        try waitForReaderMatch(pong_reader, 5000);
    }

    const payload = try gpa.alloc(u8, bench_ping_size);
    defer gpa.free(payload);
    @memset(payload, 0xab);
    payload[0] = 0;
    payload[1] = 1;
    payload[2] = 0;
    payload[3] = 0;

    const rtts = try gpa.alloc(u64, @intCast(samples));
    defer gpa.free(rtts);

    var n: usize = 0;
    var total_spins: u64 = 0;
    const pong_buf = try gpa.alloc(u8, bench_ping_size);
    defer gpa.free(pong_buf);
    // Probe handshake: the pong echoes a sentinel sample without counting it.
    // This closes the discovery asymmetry where this side has matched the
    // peer's reader but the peer has not yet matched this writer; a measured
    // sample sent in that window would be dropped by the peer's volatile
    // reader. The reference iceoryx2 harness uses the same probe scheme.
    const probe_sn: u64 = std.math.maxInt(u64);
    {
        const probe_deadline = types.monotonicNanos() + 5 * std.time.ns_per_s;
        var echoed = false;
        while (!echoed and types.monotonicNanos() < probe_deadline) {
            std.mem.writeInt(u64, @constCast(payload[4..12]), probe_sn, .little);
            if (bench_loan_publish) {
                var out = ping_writer.loan(&.{}, payload.len) catch return error.OutOfMemory;
                copyPayload(out.payload, payload);
                try out.publish(payload.len);
            } else {
                try ping_writer.write(payload);
            }
            const wait_until = types.monotonicNanos() + 20 * std.time.ns_per_ms;
            while (types.monotonicNanos() < wait_until) {
                if (bench_borrow) {
                    var borrowed_opt = pong_reader.takeBorrowed();
                    if (borrowed_opt) |*borrowed| {
                        echoed = pingSeq(borrowed.payload) == probe_sn;
                        borrowed.release();
                        if (echoed) break;
                    }
                } else if (bench_loan_take) {
                    var loan = pong_reader.takeLoan(gpa, 1) catch null;
                    if (loan) |*l| {
                        if (l.samples.len != 0) echoed = pingSeq(l.samples[0].payload) == probe_sn;
                        l.deinit(gpa);
                        if (echoed) break;
                    }
                } else if (pong_reader.takeInto(pong_buf)) |sample| {
                    echoed = pingSeq(sample.payload) == probe_sn;
                    if (echoed) break;
                }
                std.atomic.spinLoopHint();
            }
        }
        if (!echoed) return error.MatchTimeout;
    }
    while (n < samples) : (n += 1) {
        const t0 = types.monotonicNanos();
        std.mem.writeInt(u64, @constCast(payload[4..12]), @bitCast(t0), .little);
        if (bench_loan_publish) {
            var out = ping_writer.loan(&.{}, payload.len) catch return error.OutOfMemory;
            copyPayload(out.payload, payload);
            try out.publish(payload.len);
        } else {
            try ping_writer.write(payload);
        }

        var got = false;
        var got_payload: []const u8 = &.{};
        const deadline = t0 + 2 * std.time.ns_per_s;
        var spins: u32 = 0;
        while (!got) {
            if (bench_borrow) {
                var borrowed_opt = pong_reader.takeBorrowed();
                if (borrowed_opt) |*borrowed| {
                    if (pingSeq(borrowed.payload) == probe_sn) {
                        borrowed.release();
                        continue;
                    }
                    got = true;
                    got_payload = borrowed.payload;
                    if (!payloadEql(got_payload, payload)) {
                        std.debug.print("MISMATCH n={d} got_len={d} want_len={d}\n", .{ n, got_payload.len, payload.len });
                        borrowed.release();
                        return error.PayloadMismatch;
                    }
                    borrowed.release();
                }
            } else if (bench_loan_take) {
                var loan = pong_reader.takeLoan(gpa, 1) catch null;
                if (loan) |*l| {
                    // Validate while the loan (and its detached arena) is
                    // still alive; `deinit` frees the payload storage.
                    if (l.samples.len != 0) {
                        if (pingSeq(l.samples[0].payload) == probe_sn) {
                            l.deinit(gpa);
                            continue;
                        }
                        got = true;
                        got_payload = l.samples[0].payload;
                        if (!payloadEql(got_payload, payload)) {
                            std.debug.print("MISMATCH n={d} got_len={d} want_len={d}\n", .{ n, got_payload.len, payload.len });
                            l.deinit(gpa);
                            return error.PayloadMismatch;
                        }
                    }
                    l.deinit(gpa);
                }
            } else if (pong_reader.takeInto(pong_buf)) |sample| {
                if (pingSeq(sample.payload) == probe_sn) continue;
                got = true;
                got_payload = sample.payload;
            }
            if (got) break;
            spins +%= 1;
            // Avoid a clock syscall per spin; it dominates the measurement.
            if ((spins & 0xFF) == 0 and types.monotonicNanos() >= deadline) break;
            std.atomic.spinLoopHint();
        }
        if (!got) return error.Timeout;
        total_spins += spins;
        if (!bench_loan_take and !bench_borrow and !payloadEql(got_payload, payload)) return error.PayloadMismatch;
        rtts[n] = @intCast(types.monotonicNanos() - t0);
    }

    const measured = rtts[@min(bench_warmup, rtts.len)..];
    std.mem.sort(u64, measured, {}, std.sort.asc(u64));
    var sum: u64 = 0;
    for (measured) |rtt| sum += rtt;
    const p50 = measured[measured.len / 2];
    const p99 = measured[(measured.len * 99) / 100];
    std.debug.print("RESULT xping samples={d} warmup={d} min={d:.2}us mean={d:.2}us p50={d:.2}us p99={d:.2}us max={d:.2}us\n", .{
        measured.len,
        bench_warmup,
        @as(f64, @floatFromInt(measured[0])) / 1000.0,
        @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(measured.len)) / 1000.0,
        @as(f64, @floatFromInt(p50)) / 1000.0,
        @as(f64, @floatFromInt(p99)) / 1000.0,
        @as(f64, @floatFromInt(measured[measured.len - 1])) / 1000.0,
    });
    std.debug.print("spins total={d} per_sample={d:.2}\n", .{ total_spins, @as(f64, @floatFromInt(total_spins)) / @as(f64, @floatFromInt(n)) });
    if (participant.local_bus) |bus| {
        std.debug.print("local ipc published={d} received={d}\n", .{ bus.published, bus.received });
    }
}

/// Cross-process pong that runs the event loop on the application thread
/// (no background thread) with non-blocking polls.
fn crossPongSync(gpa: std.mem.Allocator, domain: u32, seconds: u64, reliable: bool) !void {
    var participant = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "xpong-sync",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
    });
    defer participant.deinit();

    const reliability: ddsz.dds.qos.ReliabilityKind = if (reliable) .reliable else .best_effort;
    const ping_reader = try participant.createReader("ddsz/bench/xping", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = reliability } },
    });
    const pong_writer = try participant.createWriter("ddsz/bench/xpong", "BenchPing", .{
        .qos = .{
            .reliability = .{ .kind = reliability },
            .history = .{ .kind = .keep_last, .depth = if (reliable) 1024 else 1 },
        },
    });
    const match_deadline = types.monotonicNanos() + 15 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try participant.step(1);
        if (matchedCount(pong_writer) > 0 and ping_reader.matchedCount() > 0) break;
    }

    const deadline = types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    var buf: [64]u8 = undefined;
    var idle_spins: u32 = 0;
    while (true) {
        try participant.step(0);
        const sample = ping_reader.takeInto(&buf) orelse {
            idle_spins +%= 1;
            if ((idle_spins & 0xFF) == 0 and types.monotonicNanos() >= deadline) break;
            continue;
        };
        pong_writer.write(sample.payload) catch {};
    }
}

/// Cross-process ping that runs the event loop on the application thread.
fn crossPingSync(gpa: std.mem.Allocator, domain: u32, samples: u64, reliable: bool) !void {
    var participant = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "xping-sync",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
    });
    defer participant.deinit();

    const reliability: ddsz.dds.qos.ReliabilityKind = if (reliable) .reliable else .best_effort;
    const ping_writer = try participant.createWriter("ddsz/bench/xping", "BenchPing", .{
        .qos = .{
            .reliability = .{ .kind = reliability },
            .history = .{ .kind = .keep_last, .depth = if (reliable) 1024 else 1 },
        },
    });
    const pong_reader = try participant.createReader("ddsz/bench/xpong", "BenchPing", .{
        .qos = .{ .reliability = .{ .kind = reliability } },
    });
    const match_deadline = types.monotonicNanos() + 15 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        try participant.step(1);
        if (matchedCount(ping_writer) > 0 and pong_reader.matchedCount() > 0) break;
    }

    var payload: [12]u8 = undefined;
    payload[0] = 0;
    payload[1] = 1;
    payload[2] = 0;
    payload[3] = 0;

    const rtts = try gpa.alloc(u64, @intCast(samples));
    defer gpa.free(rtts);

    var n: usize = 0;
    var pong_buf: [64]u8 = undefined;
    while (n < samples) : (n += 1) {
        const t0 = types.monotonicNanos();
        std.mem.writeInt(u64, payload[4..12], @bitCast(t0), .little);
        try ping_writer.write(&payload);

        var pong: ?ddsz.dds.participant.ReceivedSample = null;
        while (pong == null) {
            try participant.step(0);
            pong = pong_reader.takeInto(&pong_buf);
            if (types.monotonicNanos() - t0 > 2 * std.time.ns_per_s) return error.Timeout;
        }
        rtts[n] = @intCast(types.monotonicNanos() - t0);
    }

    std.mem.sort(u64, rtts, {}, std.sort.asc(u64));
    var sum: u64 = 0;
    for (rtts) |rtt| sum += rtt;
    const p50 = rtts[rtts.len / 2];
    const p99 = rtts[(rtts.len * 99) / 100];
    std.debug.print("RESULT xping-sync samples={d} min={d:.2}us mean={d:.2}us p50={d:.2}us p99={d:.2}us max={d:.2}us\n", .{
        samples,
        @as(f64, @floatFromInt(rtts[0])) / 1000.0,
        @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(samples)) / 1000.0,
        @as(f64, @floatFromInt(p50)) / 1000.0,
        @as(f64, @floatFromInt(p99)) / 1000.0,
        @as(f64, @floatFromInt(rtts[rtts.len - 1])) / 1000.0,
    });
}

const MultiWriterCtx = struct {
    writer: *ddsz.dds.participant.LocalWriter,
    gpa: std.mem.Allocator,
    size: usize,
    batch: usize,
    deadline: i64,
    written: u64 = 0,
};

fn multiWriterThread(ctx: *MultiWriterCtx) void {
    const payloads = ctx.gpa.alloc([]const u8, ctx.batch) catch return;
    defer ctx.gpa.free(payloads);
    const payload_buf = ctx.gpa.alloc(u8, ctx.batch * ctx.size) catch return;
    defer ctx.gpa.free(payload_buf);
    for (payloads, 0..) |*entry, i| {
        const slice = payload_buf[i * ctx.size .. (i + 1) * ctx.size];
        @memset(slice, 0xab);
        slice[0] = 0;
        slice[1] = 1;
        slice[2] = 0;
        slice[3] = 0;
        entry.* = slice;
    }
    var seq: u32 = 0;
    while (types.monotonicNanos() < ctx.deadline) {
        for (payloads) |payload| {
            std.mem.writeInt(u32, @constCast(payload[4..8]), seq, .little);
            seq +%= 1;
        }
        ctx.writer.writeBatch(payloads) catch {};
        ctx.written += ctx.batch;
    }
}

fn throughputMulti(
    gpa: std.mem.Allocator,
    domain: u32,
    seconds: u64,
    payload_size: usize,
    batch_size: usize,
    writer_count: usize,
) !void {
    const count = @min(writer_count, 16);

    var p1 = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "multi-tx",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .receive_buffer_bytes = 32 * 1024 * 1024,
    });
    defer p1.deinit();
    try p1.start();
    defer p1.stop();

    const receivers = try gpa.alloc(ddsz.Participant, count);
    defer gpa.free(receivers);
    var initialized: usize = 0;
    defer {
        var k: usize = 0;
        while (k < initialized) : (k += 1) {
            receivers[k].stop();
            receivers[k].deinit();
        }
    }

    var writers: [16]*ddsz.dds.participant.LocalWriter = undefined;
    var readers: [16]*ddsz.dds.participant.LocalReader = undefined;
    var topics: [16][64]u8 = undefined;

    var i: usize = 0;
    while (i < count) : (i += 1) {
        const topic = try std.fmt.bufPrint(&topics[i], "ddsz/bench/multi{d}", .{i});
        receivers[i] = try ddsz.Participant.init(gpa, .{
            .domain_id = domain,
            .name = "multi-rx",
            .announce_interval_ms = 1000,
            .lease_duration_ms = 5000,
            .receive_buffer_bytes = 32 * 1024 * 1024,
            .spin_us = 200,
        });
        initialized += 1;
        try receivers[i].start();
        writers[i] = try p1.createWriter(topic, "BenchSample", .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .history = .{ .kind = .keep_last, .depth = 1 },
            },
        });
        readers[i] = try receivers[i].createReader(topic, "BenchSample", .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .history = .{ .kind = .keep_last, .depth = 1 },
                .resource_limits = .{ .max_samples = 1_000_000, .max_instances = 1, .max_samples_per_instance = 1_000_000 },
            },
        });
    }

    const match_deadline = types.monotonicNanos() + 15 * std.time.ns_per_s;
    while (types.monotonicNanos() < match_deadline) {
        var matched: usize = 0;
        i = 0;
        while (i < count) : (i += 1) {
            if (matchedCount(writers[i]) > 0 and readers[i].matchedCount() > 0) matched += 1;
        }
        if (matched == count) break;
        ddsz.transport.sleepMs(1);
    }

    const size = @max(payload_size, 12);
    const batch = @max(batch_size, 1);
    const contexts = try gpa.alloc(MultiWriterCtx, count);
    defer gpa.free(contexts);
    const threads = try gpa.alloc(std.Thread, count);
    defer gpa.free(threads);
    const start = types.monotonicNanos();
    const deadline = start + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    i = 0;
    while (i < count) : (i += 1) {
        contexts[i] = .{
            .writer = writers[i],
            .gpa = gpa,
            .size = size,
            .batch = batch,
            .deadline = deadline,
        };
        threads[i] = try std.Thread.spawn(.{}, multiWriterThread, .{&contexts[i]});
    }

    var received: u64 = 0;
    while (types.monotonicNanos() < deadline) {
        i = 0;
        while (i < count) : (i += 1) received += readers[i].drainCount(gpa);
        ddsz.transport.sleepMs(0);
    }
    for (threads[0..count]) |thread| thread.join();
    i = 0;
    while (i < count) : (i += 1) received += readers[i].drainCount(gpa);

    var written: u64 = 0;
    for (contexts[0..count]) |ctx| written += ctx.written;
    const elapsed = @as(f64, @floatFromInt(types.monotonicNanos() - start)) / @as(f64, std.time.ns_per_s);
    std.debug.print("RESULT throughput-multi writers={d} payload={d} batch={d} written={d} received={d} rate={d:.0}/s bandwidth={d:.1} MiB/s\n", .{
        count,
        size,
        batch,
        written,
        received,
        @as(f64, @floatFromInt(written)) / elapsed,
        @as(f64, @floatFromInt(written * size)) / elapsed / (1024.0 * 1024.0),
    });
}

fn throughputAuto(gpa: std.mem.Allocator, domain: u32, seconds: u64, payload_size: usize) !void {
    var p1 = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "auto-tx",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .receive_buffer_bytes = 32 * 1024 * 1024,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "auto-rx",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .receive_buffer_bytes = 32 * 1024 * 1024,
        .spin_us = 200,
    });
    defer p2.deinit();
    try p1.start();
    try p2.start();
    defer p1.stop();
    defer p2.stop();

    const writer = try p1.createWriter("ddsz/bench/auto", "BenchSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .history = .{ .kind = .keep_last, .depth = 1 },
        },
    });
    const reader = try p2.createReader("ddsz/bench/auto", "BenchSample", .{
        .qos = .{
            .reliability = .{ .kind = .best_effort },
            .history = .{ .kind = .keep_last, .depth = 1 },
            .resource_limits = .{ .max_samples = 1_000_000, .max_instances = 1, .max_samples_per_instance = 1_000_000 },
        },
    });
    try waitForMatch(writer, reader, 5000);

    const size = @max(payload_size, 12);
    const payload = try gpa.alloc(u8, size);
    defer gpa.free(payload);
    @memset(payload, 0xab);
    payload[0] = 0;
    payload[1] = 1;
    payload[2] = 0;
    payload[3] = 0;

    var seq: u32 = 0;
    var written: u64 = 0;
    var received: u64 = 0;
    const start = types.monotonicNanos();
    const deadline = start + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    var since_drain: usize = 0;
    while (types.monotonicNanos() < deadline) {
        std.mem.writeInt(u32, payload[4..8], seq, .little);
        seq +%= 1;
        try writer.write(payload);
        written += 1;
        since_drain += 1;
        if (since_drain >= 4096) {
            received += reader.drainCount(gpa);
            since_drain = 0;
        }
    }
    received += reader.drainCount(gpa);
    const elapsed = @as(f64, @floatFromInt(types.monotonicNanos() - start)) / @as(f64, std.time.ns_per_s);
    std.debug.print("RESULT throughput-auto payload={d} written={d} received={d} rate={d:.0}/s bandwidth={d:.1} MiB/s\n", .{
        size,
        written,
        received,
        @as(f64, @floatFromInt(written)) / elapsed,
        @as(f64, @floatFromInt(written * size)) / elapsed / (1024.0 * 1024.0),
    });
}

/// Measure endpoint discovery/matching scaling: `count` writers and `count`
/// readers on distinct topics, all created before the discovery loop runs.
fn scaleBench(gpa: std.mem.Allocator, domain: u32, count: usize, late_index: ?usize) !void {
    const ScaleSample = struct { value: u32 };
    var owned = (try ddsz.dds.xtypes.buildOwned(gpa, ScaleSample, &.{}, "ScaleSample")) orelse
        return error.UnsupportedType;
    defer owned.deinit(gpa);
    const registration = owned.registration();

    var p1 = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "scale-writers",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
        .sedp_history_limit = bench_sedp_history,
    });
    defer p1.deinit();
    var p2 = try ddsz.Participant.init(gpa, .{
        .domain_id = domain,
        .name = "scale-readers",
        .announce_interval_ms = 100,
        .lease_duration_ms = 5000,
        .sedp_history_limit = bench_sedp_history,
    });
    defer p2.deinit();

    var writers: std.ArrayListUnmanaged(*ddsz.dds.participant.LocalWriter) = .empty;
    defer writers.deinit(gpa);
    var readers: std.ArrayListUnmanaged(*ddsz.dds.participant.LocalReader) = .empty;
    defer readers.deinit(gpa);

    const start = types.monotonicNanos();
    var topic_buf: [64]u8 = undefined;
    for (0..count) |index| {
        const topic = try std.fmt.bufPrint(&topic_buf, "ddsz/scale/{d}", .{index});
        try writers.append(gpa, try p1.createWriter(topic, "ScaleSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
            .type_info = registration,
        }));
        try readers.append(gpa, try p2.createReader(topic, "ScaleSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
            .type_info = registration,
        }));
    }
    const created = types.monotonicNanos();

    const deadline = start + 30 * std.time.ns_per_s;
    var matched = false;
    while (types.monotonicNanos() < deadline) {
        try p1.step(1);
        try p2.step(1);
        var all = true;
        for (writers.items) |writer| {
            if (writer.matched.items.len == 0) {
                all = false;
                break;
            }
        }
        if (all) {
            for (readers.items) |reader| {
                if (reader.matched.items.len == 0) {
                    all = false;
                    break;
                }
            }
        }
        if (all) {
            matched = true;
            break;
        }
    }
    const done = types.monotonicNanos();
    var writers_matched: usize = 0;
    for (writers.items) |writer| {
        if (writer.matched.items.len > 0) writers_matched += 1;
    }
    var readers_matched: usize = 0;
    for (readers.items) |reader| {
        if (reader.matched.items.len > 0) readers_matched += 1;
    }

    // Exercise the data path after discovery: one sample per topic. The first
    // delivery rebuilds the lazily-invalidated delivery cache, so this also
    // measures the post-discovery handoff.
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    var enc = try ddsz.cdr.beginEncapsulated(gpa, &payload, .cdr_le);
    try enc.write(ScaleSample{ .value = 42 });
    for (writers.items) |writer| try writer.write(payload.items);

    const deliver_start = types.monotonicNanos();
    const deliver_deadline = deliver_start + 10 * std.time.ns_per_s;
    const delivered_flags = try gpa.alloc(bool, count);
    defer gpa.free(delivered_flags);
    @memset(delivered_flags, false);
    var delivered: usize = 0;
    while (types.monotonicNanos() < deliver_deadline and delivered < count) {
        try p1.step(1);
        try p2.step(1);
        for (readers.items, 0..) |reader, index| {
            if (delivered_flags[index]) continue;
            if (reader.take(gpa)) |sample| {
                gpa.free(sample.payload);
                delivered_flags[index] = true;
                delivered += 1;
            }
        }
    }
    const delivered_ns = types.monotonicNanos() - deliver_start;

    var late_matched = false;
    var late_match_ns: i64 = 0;
    var late_delivered = false;
    var late_writer_matched = false;
    var late_endpoint_present = false;
    var late_remote: usize = 0;
    var late_peers: [2]usize = .{ 0, 0 };
    if (late_index) |index| {
        if (index >= count) return error.InvalidArguments;
        var p3 = try ddsz.Participant.init(gpa, .{
            .domain_id = domain,
            .name = "scale-late",
            .announce_interval_ms = 100,
            .lease_duration_ms = 5000,
            .sedp_history_limit = bench_sedp_history,
        });
        defer p3.deinit();
        const topic = try std.fmt.bufPrint(&topic_buf, "ddsz/scale/{d}", .{index});
        const late_reader = try p3.createReader(topic, "ScaleSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
            .type_info = registration,
        });
        const late_start = types.monotonicNanos();
        const late_deadline = late_start + 30 * std.time.ns_per_s;
        while (types.monotonicNanos() < late_deadline) {
            try p1.step(1);
            try p2.step(1);
            try p3.step(1);
            if (late_reader.matched.items.len > 0) {
                late_matched = true;
                break;
            }
        }
        late_match_ns = types.monotonicNanos() - late_start;
        if (late_matched) {
            const writer = writers.items[index];
            const writer_match_deadline = types.monotonicNanos() + 30 * std.time.ns_per_s;
            while (types.monotonicNanos() < writer_match_deadline) {
                late_writer_matched = false;
                for (writer.matched.items) |entry| {
                    if (entry.guid.eql(late_reader.guid)) {
                        late_writer_matched = true;
                        break;
                    }
                }
                if (late_writer_matched) break;
                try p1.step(1);
                try p2.step(1);
                try p3.step(1);
            }
            late_peers = .{ p1.participantCount(), p3.participantCount() };
            late_endpoint_present = p1.remote_endpoints.contains(late_reader.guid);
            late_remote = p1.remoteEndpointCount();
            try writer.write(payload.items);
            const recv_deadline = types.monotonicNanos() + 10 * std.time.ns_per_s;
            while (types.monotonicNanos() < recv_deadline) {
                try p1.step(1);
                try p2.step(1);
                try p3.step(1);
                if (late_reader.take(gpa)) |sample| {
                    gpa.free(sample.payload);
                    late_delivered = true;
                    break;
                }
            }
        }
    }

    var rusage: std.os.linux.rusage = undefined;
    _ = std.os.linux.getrusage(std.os.linux.rusage.SELF, &rusage);
    std.debug.print(
        "{{\"engine\":\"ddsz\",\"mode\":\"scale\",\"endpoints\":{d},\"create_ms\":{d:.1},\"match_ms\":{d:.1},\"matched\":{},\"writers_matched\":{d},\"readers_matched\":{d},\"delivered\":{d},\"deliver_ms\":{d:.1},\"late_matched\":{},\"late_match_ms\":{d:.1},\"late_delivered\":{},\"late_writer_matched\":{},\"late_endpoint\":{},\"late_remote\":{d},\"late_peers\":[{d},{d}],\"maxrss_kb\":{d}}}\n",
        .{
            count,
            @as(f64, @floatFromInt(created - start)) / 1_000_000.0,
            @as(f64, @floatFromInt(done - created)) / 1_000_000.0,
            matched,
            writers_matched,
            readers_matched,
            delivered,
            @as(f64, @floatFromInt(delivered_ns)) / 1_000_000.0,
            late_matched,
            @as(f64, @floatFromInt(late_match_ns)) / 1_000_000.0,
            late_delivered,
            late_writer_matched,
            late_endpoint_present,
            late_remote,
            late_peers[0],
            late_peers[1],
            rusage.maxrss,
        },
    );
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.smp_allocator;
    var args = init.args.iterate();
    _ = args.next();
    const mode = args.next() orelse {
        usage();
        return error.InvalidArguments;
    };
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_FRAGMENT")) |text| {
        bench_fragment_size = std.fmt.parseInt(u16, text, 10) catch bench_fragment_size;
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_DATAGRAM")) |text| {
        bench_max_datagram = std.fmt.parseInt(usize, text, 10) catch bench_max_datagram;
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_SEDP_HISTORY")) |text| {
        bench_sedp_history = std.fmt.parseInt(usize, text, 10) catch bench_sedp_history;
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_DRAIN")) |text| {
        bench_drain_count = std.mem.eql(u8, text, "count");
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_LOCAL_IPC")) |text| {
        bench_local_ipc = !std.mem.eql(u8, text, "0");
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_IPC_PAYLOAD")) |text| {
        bench_local_ipc_max_payload = std.fmt.parseInt(u32, text, 10) catch bench_local_ipc_max_payload;
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_IPC_ZC_THRESHOLD")) |text| {
        bench_local_ipc_zc_threshold = std.fmt.parseInt(u32, text, 10) catch bench_local_ipc_zc_threshold;
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_LOAN")) |text| {
        bench_loan_publish = !std.mem.eql(u8, text, "0");
        bench_loan_take = bench_loan_publish;
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_LOAN_TAKE")) |text| {
        bench_loan_take = !std.mem.eql(u8, text, "0");
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_BORROW")) |text| {
        bench_borrow = !std.mem.eql(u8, text, "0");
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_SERIALIZE")) |text| {
        bench_serialize = !std.mem.eql(u8, text, "0");
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_VALIDATE")) |text| {
        bench_validate = !std.mem.eql(u8, text, "0");
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_SPIN_STEP")) |text| {
        bench_spin_step = !std.mem.eql(u8, text, "0");
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_PING_SIZE")) |text| {
        bench_ping_size = std.fmt.parseInt(usize, text, 10) catch bench_ping_size;
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_LEAN")) |text| {
        bench_local_ipc_lean = !std.mem.eql(u8, text, "0");
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_GROW")) |text| {
        bench_grow = !std.mem.eql(u8, text, "0");
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_READER_DEPTH")) |text| {
        bench_reader_depth = std.fmt.parseInt(i32, text, 10) catch bench_reader_depth;
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_COARSE_TS")) |text| {
        bench_ts_mode = if (std.mem.eql(u8, text, "0")) .auto else .coarse;
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_EXACT_TS")) |text| {
        bench_ts_mode = if (std.mem.eql(u8, text, "0")) .auto else .exact;
    }
    if (dlsym(null, "memcmp")) |ptr| libc_memcmp = @ptrCast(@alignCast(ptr));
    if (dlsym(null, "memset")) |ptr| libc_memset = @ptrCast(@alignCast(ptr));
    if (dlsym(null, "memcpy")) |ptr| libc_memcpy = @ptrCast(@alignCast(ptr));
    if (std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_WARMUP")) |text| {
        bench_warmup = std.fmt.parseInt(usize, text, 10) catch bench_warmup;
    }
    if (std.mem.eql(u8, mode, "throughput")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 120));
        const seconds = try parseU64(args.next(), 5);
        const payload_size: usize = @intCast(try parseU64(args.next(), 256));
        const batch_size: usize = @intCast(try parseU64(args.next(), 32));
        try throughput(gpa, domain, seconds, payload_size, batch_size, false, std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_TCP") != null);
    } else if (std.mem.eql(u8, mode, "throughput-stepped")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 125));
        const seconds = try parseU64(args.next(), 5);
        const payload_size: usize = @intCast(try parseU64(args.next(), 256));
        const batch_size: usize = @intCast(try parseU64(args.next(), 32));
        try throughputStepped(gpa, domain, seconds, payload_size, batch_size, false, false);
    } else if (std.mem.eql(u8, mode, "throughput-stepped-reliable")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 126));
        const seconds = try parseU64(args.next(), 5);
        const payload_size: usize = @intCast(try parseU64(args.next(), 256));
        const batch_size: usize = @intCast(try parseU64(args.next(), 32));
        try throughputStepped(gpa, domain, seconds, payload_size, batch_size, true, false);
    } else if (std.mem.eql(u8, mode, "throughput-loan")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 129));
        const seconds = try parseU64(args.next(), 5);
        const payload_size: usize = @intCast(try parseU64(args.next(), 256));
        const batch_size: usize = @intCast(try parseU64(args.next(), 32));
        try throughputLoan(gpa, domain, seconds, payload_size, batch_size);
    } else if (std.mem.eql(u8, mode, "throughput-stepped-batch")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 128));
        const seconds = try parseU64(args.next(), 5);
        const payload_size: usize = @intCast(try parseU64(args.next(), 256));
        const batch_size: usize = @intCast(try parseU64(args.next(), 32));
        try throughputStepped(gpa, domain, seconds, payload_size, batch_size, false, true);
    } else if (std.mem.eql(u8, mode, "throughput-reliable")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 124));
        const seconds = try parseU64(args.next(), 5);
        const payload_size: usize = @intCast(try parseU64(args.next(), 256));
        const batch_size: usize = @intCast(try parseU64(args.next(), 32));
        try throughput(gpa, domain, seconds, payload_size, batch_size, true, std.process.Environ.getPosix(init.environ, "DDSZ_BENCH_TCP") != null);
    } else if (std.mem.eql(u8, mode, "latency-sync")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 123));
        const samples = try parseU64(args.next(), 10000);
        try latencySync(gpa, domain, samples);
    } else if (std.mem.eql(u8, mode, "latency")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 121));
        const samples = try parseU64(args.next(), 10000);
        try latency(gpa, domain, samples);
    } else if (std.mem.eql(u8, mode, "discovery")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 122));
        try discovery(gpa, domain);
    } else if (std.mem.eql(u8, mode, "discovery-sync")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 123));
        try discoverySync(gpa, domain);
    } else if (std.mem.eql(u8, mode, "pub")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 150));
        const seconds = try parseU64(args.next(), 5);
        const payload_size: usize = @intCast(try parseU64(args.next(), 256));
        const batch_size: usize = @intCast(try parseU64(args.next(), 32));
        try crossPub(gpa, domain, seconds, payload_size, batch_size, false);
    } else if (std.mem.eql(u8, mode, "pub-reliable")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 152));
        const seconds = try parseU64(args.next(), 5);
        const payload_size: usize = @intCast(try parseU64(args.next(), 256));
        const batch_size: usize = @intCast(try parseU64(args.next(), 32));
        try crossPub(gpa, domain, seconds, payload_size, batch_size, true);
    } else if (std.mem.eql(u8, mode, "sub")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 150));
        const seconds = try parseU64(args.next(), 5);
        try crossSub(gpa, domain, seconds, false);
    } else if (std.mem.eql(u8, mode, "sub-reliable")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 152));
        const seconds = try parseU64(args.next(), 5);
        try crossSub(gpa, domain, seconds, true);
    } else if (std.mem.eql(u8, mode, "pong")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 151));
        const seconds = try parseU64(args.next(), 10);
        try crossPong(gpa, domain, seconds);
    } else if (std.mem.eql(u8, mode, "ping")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 151));
        const samples = try parseU64(args.next(), 5000);
        try crossPing(gpa, domain, samples);
    } else if (std.mem.eql(u8, mode, "pong-wait")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 151));
        const seconds = try parseU64(args.next(), 10);
        try crossPongWait(gpa, domain, seconds);
    } else if (std.mem.eql(u8, mode, "ack-sub")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 153));
        const seconds = try parseU64(args.next(), 10);
        const ack_interval_us = try parseU64(args.next(), 1000);
        try crossAckSub(gpa, domain, seconds, ack_interval_us);
    } else if (std.mem.eql(u8, mode, "ack-pub")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 153));
        const samples = try parseU64(args.next(), 500);
        const ack_interval_us = try parseU64(args.next(), 1000);
        try crossAckPub(gpa, domain, samples, ack_interval_us);
    } else if (std.mem.eql(u8, mode, "ping-wait")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 151));
        const samples = try parseU64(args.next(), 5000);
        try crossPingWait(gpa, domain, samples);
    } else if (std.mem.eql(u8, mode, "pong-sync")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 151));
        const seconds = try parseU64(args.next(), 10);
        try crossPongSync(gpa, domain, seconds, false);
    } else if (std.mem.eql(u8, mode, "ping-sync")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 151));
        const samples = try parseU64(args.next(), 5000);
        try crossPingSync(gpa, domain, samples, false);
    } else if (std.mem.eql(u8, mode, "pong-sync-reliable")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 151));
        const seconds = try parseU64(args.next(), 10);
        try crossPongSync(gpa, domain, seconds, true);
    } else if (std.mem.eql(u8, mode, "ping-sync-reliable")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 151));
        const samples = try parseU64(args.next(), 5000);
        try crossPingSync(gpa, domain, samples, true);
    } else if (std.mem.eql(u8, mode, "scale")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 170));
        const endpoints: usize = @intCast(try parseU64(args.next(), 100));
        try scaleBench(gpa, domain, endpoints, null);
    } else if (std.mem.eql(u8, mode, "scale-late")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 170));
        const endpoints: usize = @intCast(try parseU64(args.next(), 100));
        const late_index: usize = @intCast(try parseU64(args.next(), 0));
        try scaleBench(gpa, domain, endpoints, late_index);
    } else if (std.mem.eql(u8, mode, "security")) {
        const seconds = try parseU64(args.next(), 2);
        const payload_size: usize = @intCast(try parseU64(args.next(), 256));
        const key_bits = try parseU64(args.next(), 128);
        try securityBench(seconds, payload_size, key_bits);
    } else if (std.mem.eql(u8, mode, "throughput-auto")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 161));
        const seconds = try parseU64(args.next(), 3);
        const payload_size: usize = @intCast(try parseU64(args.next(), 256));
        try throughputAuto(gpa, domain, seconds, payload_size);
    } else if (std.mem.eql(u8, mode, "throughput-multi")) {
        const domain: u32 = @intCast(try parseU64(args.next(), 160));
        const seconds = try parseU64(args.next(), 3);
        const payload_size: usize = @intCast(try parseU64(args.next(), 256));
        const batch_size: usize = @intCast(try parseU64(args.next(), 32));
        const writer_count: usize = @intCast(try parseU64(args.next(), 4));
        try throughputMulti(gpa, domain, seconds, payload_size, batch_size, writer_count);
    } else {
        usage();
        return error.InvalidArguments;
    }
}
