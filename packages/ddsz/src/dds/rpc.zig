//! Remote Procedure Calls over DDS (DDS-RPC 1.0).
//!
//! Requests and replies use the DDS-RPC `RequestHeader`/`ReplyHeader` wire
//! layout on top of ordinary DDS topics (`rq/<service>` and `rr/<service>`).
//! Correlation uses the request's RTPS SampleIdentity, which the replier
//! copies into `ReplyHeader.related_request_id` and into the reply's inline
//! `related_sample_identity`.

const std = @import("std");
const cdr = @import("../cdr.zig");
const types = @import("../rtps/types.zig");
const participant_mod = @import("participant.zig");
const qos = @import("qos.zig");

const Participant = participant_mod.Participant;
const LocalWriter = participant_mod.LocalWriter;
const LocalReader = participant_mod.LocalReader;

pub const RemoteException = enum(u32) {
    ok = 0,
    unsupported = 1,
    invalid_argument = 2,
    out_of_resources = 3,
    unknown_operation = 4,
    unknown_exception = 5,
};

pub const RequestHeader = struct {
    request_id: types.SampleIdentity = .{},
    /// CDR string<255>. Owned when decoded, borrowed when encoding.
    instance_name: []const u8 = "",
};

pub const ReplyHeader = struct {
    related_request_id: types.SampleIdentity = .{},
    remote_ex: RemoteException = .ok,
};

pub const Options = struct {
    reliability: qos.ReliabilityKind = .reliable,
    history_depth: i32 = 8,
    /// Passed in `RequestHeader.instance_name`. Borrowed; it must outlive the
    /// requester.
    instance_name: []const u8 = "",
};

fn encodeIdentity(enc: *cdr.Encoder, identity: types.SampleIdentity) cdr.Error!void {
    const guid = identity.writer_guid.toBytes();
    try enc.writeRaw(&guid);
    try enc.writeI32(identity.sequence_number.high);
    try enc.writeU32(identity.sequence_number.low);
}

fn decodeIdentity(dec: *cdr.Decoder) cdr.Error!types.SampleIdentity {
    const guid_bytes = try dec.readRaw(16);
    var bytes: [16]u8 = undefined;
    @memcpy(&bytes, guid_bytes);
    return .{
        .writer_guid = types.Guid.fromBytes(bytes),
        .sequence_number = .{
            .high = try dec.readI32(),
            .low = try dec.readU32(),
        },
    };
}

pub fn encodeRequest(
    gpa: std.mem.Allocator,
    header: RequestHeader,
    body: anytype,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    _ = try cdr.beginEncapsulated(gpa, &buf, .cdr_le);
    var enc = cdr.Encoder.init(gpa, &buf, .little);
    try encodeIdentity(&enc, header.request_id);
    try enc.writeString(header.instance_name);
    try enc.write(body);
    return buf.toOwnedSlice(gpa);
}

pub fn encodeReply(
    gpa: std.mem.Allocator,
    header: ReplyHeader,
    body: anytype,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    _ = try cdr.beginEncapsulated(gpa, &buf, .cdr_le);
    var enc = cdr.Encoder.init(gpa, &buf, .little);
    try encodeIdentity(&enc, header.related_request_id);
    try enc.writeU32(@intFromEnum(header.remote_ex));
    try enc.write(body);
    return buf.toOwnedSlice(gpa);
}

pub fn Request(comptime Req: type) type {
    return struct {
        header: RequestHeader,
        body: Req,

        pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            gpa.free(self.header.instance_name);
            cdr.freeDecoded(Req, &self.body, gpa);
            self.* = undefined;
        }
    };
}

pub fn Reply(comptime Rep: type) type {
    return struct {
        header: ReplyHeader,
        body: Rep,

        pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            cdr.freeDecoded(Rep, &self.body, gpa);
            self.* = undefined;
        }
    };
}

pub fn decodeRequest(gpa: std.mem.Allocator, comptime Req: type, payload: []const u8) !Request(Req) {
    const hdr = try cdr.parseEncapsulation(payload);
    if (payload.len < cdr.ENCAPSULATION_SIZE) return error.EndOfBuffer;
    var dec = cdr.Decoder.initWithVersion(
        payload[cdr.ENCAPSULATION_SIZE..],
        hdr.representation.endian(),
        hdr.representation.version(),
    );
    const request_id = try decodeIdentity(&dec);
    const name = try dec.readString();
    const owned_name = try gpa.dupe(u8, name);
    errdefer gpa.free(owned_name);
    return .{
        .header = .{ .request_id = request_id, .instance_name = owned_name },
        .body = try cdr.decodeAlloc(&dec, Req, gpa),
    };
}

pub fn decodeReply(gpa: std.mem.Allocator, comptime Rep: type, payload: []const u8) !Reply(Rep) {
    const hdr = try cdr.parseEncapsulation(payload);
    if (payload.len < cdr.ENCAPSULATION_SIZE) return error.EndOfBuffer;
    var dec = cdr.Decoder.initWithVersion(
        payload[cdr.ENCAPSULATION_SIZE..],
        hdr.representation.endian(),
        hdr.representation.version(),
    );
    const related = try decodeIdentity(&dec);
    const code = try dec.readU32();
    return .{
        .header = .{
            .related_request_id = related,
            .remote_ex = std.enums.fromInt(RemoteException, code) orelse .unknown_exception,
        },
        .body = try cdr.decodeAlloc(&dec, Rep, gpa),
    };
}

fn pump(participant: *Participant) !void {
    if (participant.running.load(.acquire)) {
        _ = std.os.linux.nanosleep(&std.os.linux.timespec{ .sec = 0, .nsec = 200_000 }, null);
    } else {
        try participant.step(1);
    }
}

fn deadlineFor(timeout_ms: i32) i64 {
    if (timeout_ms < 0) return std.math.maxInt(i64);
    return types.monotonicNanos() +| @as(i64, timeout_ms) * std.time.ns_per_ms;
}

fn serviceName(gpa: std.mem.Allocator, prefix: []const u8, service: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}{s}", .{ prefix, service });
}

pub fn Requester(comptime Req: type, comptime Rep: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        participant: *Participant,
        request_writer: *LocalWriter,
        reply_reader: *LocalReader,
        request_guid: types.Guid,
        next_request_id: i64 = 1,
        instance_name: []const u8,

        pub fn init(participant: *Participant, service: []const u8, options: Options) !Self {
            const gpa = participant.gpa;
            const request_topic = try serviceName(gpa, "rq/", service);
            defer gpa.free(request_topic);
            const reply_topic = try serviceName(gpa, "rr/", service);
            defer gpa.free(reply_topic);
            const request_type = try std.fmt.allocPrint(gpa, "{s}_Request", .{service});
            defer gpa.free(request_type);
            const reply_type = try std.fmt.allocPrint(gpa, "{s}_Reply", .{service});
            defer gpa.free(reply_type);

            const request_writer = try participant.createWriter(request_topic, request_type, .{
                .qos = .{
                    .reliability = .{ .kind = options.reliability },
                    .history = .{ .kind = .keep_last, .depth = options.history_depth },
                },
            });
            errdefer participant.destroyWriter(request_writer);
            const reply_reader = try participant.createReader(reply_topic, reply_type, .{
                .qos = .{
                    .reliability = .{ .kind = options.reliability },
                    .history = .{ .kind = .keep_last, .depth = options.history_depth },
                },
            });
            errdefer participant.destroyReader(reply_reader);
            return .{
                .gpa = gpa,
                .participant = participant,
                .request_writer = request_writer,
                .reply_reader = reply_reader,
                .request_guid = request_writer.guid,
                .instance_name = options.instance_name,
            };
        }

        /// Wait until both the request writer and reply reader are matched.
        pub fn waitForServer(self: *Self, timeout_ms: i32) !void {
            const deadline = deadlineFor(timeout_ms);
            while (types.monotonicNanos() < deadline) {
                if (self.request_writer.matchedCount() > 0 and self.reply_reader.matchedCount() > 0) return;
                try pump(self.participant);
            }
            return error.Timeout;
        }

        /// Send one request and wait for the reply carrying its request id.
        /// The returned body may own strings/sequences; release it with
        /// `reply.deinit(gpa)`.
        pub fn call(self: *Self, request: Req, timeout_ms: i32) !Reply(Rep) {
            const deadline = deadlineFor(timeout_ms);
            try self.waitForServer(timeout_ms);
            const request_id = types.SampleIdentity{
                .writer_guid = self.request_guid,
                .sequence_number = types.SequenceNumber.fromI64(self.next_request_id),
            };
            self.next_request_id +%= 1;
            const payload = try encodeRequest(self.gpa, .{
                .request_id = request_id,
                .instance_name = self.instance_name,
            }, request);
            defer self.gpa.free(payload);
            try self.request_writer.write(payload);

            while (types.monotonicNanos() < deadline) {
                try pump(self.participant);
                while (self.reply_reader.take(self.gpa)) |sample| {
                    defer self.gpa.free(sample.payload);
                    var reply = decodeReply(self.gpa, Rep, sample.payload) catch continue;
                    if (reply.header.related_request_id.eql(request_id)) return reply;
                    reply.deinit(self.gpa);
                }
            }
            return error.Timeout;
        }

        pub fn deinit(self: *Self) void {
            self.participant.destroyReader(self.reply_reader);
            self.participant.destroyWriter(self.request_writer);
        }
    };
}

pub fn Replier(comptime Req: type, comptime Rep: type) type {
    return struct {
        const Self = @This();
        pub const Handler = *const fn (context: ?*anyopaque, request: *const Req) Rep;

        gpa: std.mem.Allocator,
        participant: *Participant,
        request_reader: *LocalReader,
        reply_writer: *LocalWriter,
        context: ?*anyopaque,
        handler: Handler,

        pub fn init(
            participant: *Participant,
            service: []const u8,
            context: ?*anyopaque,
            handler: Handler,
            options: Options,
        ) !Self {
            const gpa = participant.gpa;
            const request_topic = try serviceName(gpa, "rq/", service);
            defer gpa.free(request_topic);
            const reply_topic = try serviceName(gpa, "rr/", service);
            defer gpa.free(reply_topic);
            const request_type = try std.fmt.allocPrint(gpa, "{s}_Request", .{service});
            defer gpa.free(request_type);
            const reply_type = try std.fmt.allocPrint(gpa, "{s}_Reply", .{service});
            defer gpa.free(reply_type);

            const request_reader = try participant.createReader(request_topic, request_type, .{
                .qos = .{
                    .reliability = .{ .kind = options.reliability },
                    .history = .{ .kind = .keep_last, .depth = options.history_depth },
                },
            });
            errdefer participant.destroyReader(request_reader);
            const reply_writer = try participant.createWriter(reply_topic, reply_type, .{
                .qos = .{
                    .reliability = .{ .kind = options.reliability },
                    .history = .{ .kind = .keep_last, .depth = options.history_depth },
                },
            });
            errdefer participant.destroyWriter(reply_writer);
            return .{
                .gpa = gpa,
                .participant = participant,
                .request_reader = request_reader,
                .reply_writer = reply_writer,
                .context = context,
                .handler = handler,
            };
        }

        /// Process at most one request. Returns false on timeout.
        pub fn serve(self: *Self, timeout_ms: i32) !bool {
            const deadline = deadlineFor(timeout_ms);
            while (types.monotonicNanos() < deadline) {
                try pump(self.participant);
                const sample = self.request_reader.take(self.gpa) orelse continue;
                defer self.gpa.free(sample.payload);
                var request = decodeRequest(self.gpa, Req, sample.payload) catch continue;
                defer request.deinit(self.gpa);
                const body = self.handler(self.context, &request.body);
                const payload = try encodeReply(self.gpa, .{
                    .related_request_id = request.header.request_id,
                    .remote_ex = .ok,
                }, body);
                defer self.gpa.free(payload);
                try self.reply_writer.writeWithParams(payload, .{
                    .related_sample_identity = request.header.request_id,
                });
                return true;
            }
            return false;
        }

        pub fn deinit(self: *Self) void {
            self.participant.destroyWriter(self.reply_writer);
            self.participant.destroyReader(self.request_reader);
        }
    };
}

/// ROS 2 (Humble) service wire mapping.
///
/// A service named `add_two_ints` uses two hidden DDS topics:
/// `rq/add_two_intsRequest` with type
/// `<pkg>::srv::dds_::<Srv>_Request_`, and `rr/add_two_intsReply` with type
/// `<pkg>::srv::dds_::<Srv>_Response_`. Unlike DDS-RPC, the payload is the
/// plain request/response struct without a RequestHeader; correlation uses
/// the reply's `related_sample_identity` inline QoS, which carries the
/// request's RTPS SampleIdentity. `ddsz-idlc --ros2` emits the matching type
/// names for a `.idl` service description.
pub fn ros2RequestTopic(gpa: std.mem.Allocator, service: []const u8) ![]u8 {
    const name = if (service.len > 0 and service[0] == '/') service[1..] else service;
    return std.fmt.allocPrint(gpa, "rq/{s}Request", .{name});
}

pub fn ros2ReplyTopic(gpa: std.mem.Allocator, service: []const u8) ![]u8 {
    const name = if (service.len > 0 and service[0] == '/') service[1..] else service;
    return std.fmt.allocPrint(gpa, "rr/{s}Reply", .{name});
}

pub const Ros2Dialect = enum { fastdds, cyclonedds };

pub const Ros2Options = struct {
    /// ROS 2 service mapping used by the peer's RMW implementation. FastDDS
    /// serializes the bare request/response and correlates through the
    /// reply's `related_sample_identity`; CycloneDDS prefixes a 16-byte
    /// `{guid, seq}` header to both messages and echoes it in the reply.
    /// The server detects the dialect per request, so only clients need to
    /// set it.
    dialect: Ros2Dialect = .fastdds,
    reliability: qos.ReliabilityKind = .reliable,
    history_depth: i32 = 10,
    /// Fully qualified ROS 2 type names, for example
    /// `example_interfaces::srv::dds_::AddTwoInts_Request_` and its
    /// `_Response_` counterpart.
    request_type: []const u8,
    reply_type: []const u8,
};

/// CycloneDDS ROS 2 service prefix (`cdds_request_header_t`).
pub const Ros2Header = struct {
    guid: u64,
    seq: i64,
};

fn randomU64() u64 {
    var seed: [8]u8 = undefined;
    _ = std.os.linux.getrandom(&seed, seed.len, 0);
    return std.mem.readInt(u64, &seed, .little);
}

fn ros2WriterOptions(options: Ros2Options) participant_mod.WriterOptions {
    return .{ .qos = .{
        .reliability = .{ .kind = options.reliability },
        .history = .{ .kind = .keep_last, .depth = options.history_depth },
    } };
}

fn ros2ReaderOptions(options: Ros2Options) participant_mod.ReaderOptions {
    return .{ .qos = .{
        .reliability = .{ .kind = options.reliability },
        .history = .{ .kind = .keep_last, .depth = options.history_depth },
    } };
}

fn encodePlain(gpa: std.mem.Allocator, value: anytype) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    _ = try cdr.beginEncapsulated(gpa, &buf, .cdr_le);
    var enc = cdr.Encoder.init(gpa, &buf, .little);
    try enc.write(value);
    return buf.toOwnedSlice(gpa);
}

fn encodeWithHeader(gpa: std.mem.Allocator, header: Ros2Header, value: anytype) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    _ = try cdr.beginEncapsulated(gpa, &buf, .cdr_le);
    var enc = cdr.Encoder.init(gpa, &buf, .little);
    try enc.writeU64(header.guid);
    try enc.writeI64(header.seq);
    try enc.write(value);
    return buf.toOwnedSlice(gpa);
}

fn ros2Decoder(payload: []const u8) !cdr.Decoder {
    const hdr = try cdr.parseEncapsulation(payload);
    if (payload.len < cdr.ENCAPSULATION_SIZE) return error.EndOfBuffer;
    return cdr.Decoder.initWithVersion(
        payload[cdr.ENCAPSULATION_SIZE..],
        hdr.representation.endian(),
        hdr.representation.version(),
    );
}

/// Decode a bare payload and require that it consumes every byte. A
/// CycloneDDS header-prefixed payload always leaves exactly 16 bytes, because
/// the bare decoder reads the header as the first body bytes.
fn decodePlainExact(gpa: std.mem.Allocator, comptime T: type, payload: []const u8) !T {
    var dec = try ros2Decoder(payload);
    var value = try cdr.decodeAlloc(&dec, T, gpa);
    errdefer cdr.freeDecoded(T, &value, gpa);
    if (dec.remaining() != 0) return error.TypeMismatch;
    return value;
}

fn decodeWithHeader(gpa: std.mem.Allocator, comptime T: type, payload: []const u8, header: *Ros2Header) !T {
    var dec = try ros2Decoder(payload);
    header.* = .{ .guid = try dec.readU64(), .seq = try dec.readI64() };
    var value = try cdr.decodeAlloc(&dec, T, gpa);
    errdefer cdr.freeDecoded(T, &value, gpa);
    if (dec.remaining() != 0) return error.TypeMismatch;
    return value;
}

/// Typed ROS 2 service client. `call` sends one request and returns the
/// matching reply. The FastDDS dialect uses the request's RTPS identity and
/// the reply's `related_sample_identity`; the CycloneDDS dialect uses the
/// echoed `{guid, seq}` header. Types with owned fields (strings, sequences)
/// must be released with `cdr.freeDecoded` by the caller.
pub fn Ros2Client(comptime Req: type, comptime Rep: type) type {
    return struct {
        const Self = @This();

        gpa: std.mem.Allocator,
        participant: *Participant,
        request_writer: *LocalWriter,
        reply_reader: *LocalReader,
        dialect: Ros2Dialect,
        client_guid: u64 = 0,
        next_seq: i64 = 1,

        pub fn init(participant: *Participant, service: []const u8, options: Ros2Options) !Self {
            const gpa = participant.gpa;
            const request_topic = try ros2RequestTopic(gpa, service);
            defer gpa.free(request_topic);
            const reply_topic = try ros2ReplyTopic(gpa, service);
            defer gpa.free(reply_topic);
            const request_writer = try participant.createWriter(request_topic, options.request_type, ros2WriterOptions(options));
            errdefer participant.destroyWriter(request_writer);
            const reply_reader = try participant.createReader(reply_topic, options.reply_type, ros2ReaderOptions(options));
            errdefer participant.destroyReader(reply_reader);
            return .{
                .gpa = gpa,
                .participant = participant,
                .request_writer = request_writer,
                .reply_reader = reply_reader,
                .dialect = options.dialect,
                .client_guid = if (options.dialect == .cyclonedds) randomU64() else 0,
            };
        }

        /// Wait until the request writer and reply reader are both matched.
        pub fn waitForServer(self: *Self, timeout_ms: i32) !void {
            const deadline = deadlineFor(timeout_ms);
            while (types.monotonicNanos() < deadline) {
                if (self.request_writer.matchedCount() > 0 and self.reply_reader.matchedCount() > 0) return;
                try pump(self.participant);
            }
            return error.Timeout;
        }

        pub fn call(self: *Self, request: Req, timeout_ms: i32) !Rep {
            const deadline = deadlineFor(timeout_ms);
            try self.waitForServer(timeout_ms);
            return switch (self.dialect) {
                .fastdds => self.callFastdds(request, deadline),
                .cyclonedds => self.callCyclonedds(request, deadline),
            };
        }

        fn callFastdds(self: *Self, request: Req, deadline: i64) !Rep {
            const payload = try encodePlain(self.gpa, request);
            defer self.gpa.free(payload);
            const request_id = try self.request_writer.writeWithIdentity(payload);
            while (types.monotonicNanos() < deadline) {
                try pump(self.participant);
                const sample = self.reply_reader.take(self.gpa) orelse continue;
                defer self.gpa.free(sample.payload);
                if (!sample.related_sample_identity.eql(request_id)) continue;
                return decodePlainExact(self.gpa, Rep, sample.payload) catch continue;
            }
            return error.Timeout;
        }

        fn callCyclonedds(self: *Self, request: Req, deadline: i64) !Rep {
            const header: Ros2Header = .{ .guid = self.client_guid, .seq = self.next_seq };
            self.next_seq +%= 1;
            const payload = try encodeWithHeader(self.gpa, header, request);
            defer self.gpa.free(payload);
            try self.request_writer.write(payload);
            while (types.monotonicNanos() < deadline) {
                try pump(self.participant);
                const sample = self.reply_reader.take(self.gpa) orelse continue;
                defer self.gpa.free(sample.payload);
                var reply_header: Ros2Header = undefined;
                var reply = decodeWithHeader(self.gpa, Rep, sample.payload, &reply_header) catch continue;
                if (reply_header.guid != header.guid or reply_header.seq != header.seq) {
                    cdr.freeDecoded(Rep, &reply, self.gpa);
                    continue;
                }
                return reply;
            }
            return error.Timeout;
        }

        pub fn deinit(self: *Self) void {
            self.participant.destroyReader(self.reply_reader);
            self.participant.destroyWriter(self.request_writer);
        }
    };
}

/// Typed ROS 2 service replier. `serve` takes one request, invokes the
/// handler, and writes the reply with the request's RTPS identity as its
/// `related_sample_identity`.
pub fn Ros2Service(comptime Req: type, comptime Rep: type) type {
    return struct {
        const Self = @This();
        pub const Handler = *const fn (context: ?*anyopaque, request: *const Req) Rep;

        gpa: std.mem.Allocator,
        participant: *Participant,
        request_reader: *LocalReader,
        reply_writer: *LocalWriter,
        context: ?*anyopaque,
        handler: Handler,

        pub fn init(
            participant: *Participant,
            service: []const u8,
            options: Ros2Options,
            context: ?*anyopaque,
            handler: Handler,
        ) !Self {
            const gpa = participant.gpa;
            const request_topic = try ros2RequestTopic(gpa, service);
            defer gpa.free(request_topic);
            const reply_topic = try ros2ReplyTopic(gpa, service);
            defer gpa.free(reply_topic);
            const request_reader = try participant.createReader(request_topic, options.request_type, ros2ReaderOptions(options));
            errdefer participant.destroyReader(request_reader);
            const reply_writer = try participant.createWriter(reply_topic, options.reply_type, ros2WriterOptions(options));
            errdefer participant.destroyWriter(reply_writer);
            return .{
                .gpa = gpa,
                .participant = participant,
                .request_reader = request_reader,
                .reply_writer = reply_writer,
                .context = context,
                .handler = handler,
            };
        }

        /// Process at most one request. Returns false on timeout. The request
        /// dialect is detected from the payload: a bare body is FastDDS, a
        /// 16-byte `{guid, seq}` prefix is CycloneDDS. The reply uses the
        /// same mapping.
        pub fn serve(self: *Self, timeout_ms: i32) !bool {
            const deadline = deadlineFor(timeout_ms);
            while (types.monotonicNanos() < deadline) {
                try pump(self.participant);
                const sample = self.request_reader.take(self.gpa) orelse continue;
                defer self.gpa.free(sample.payload);
                var request: Req = undefined;
                var header: ?Ros2Header = null;
                if (decodePlainExact(self.gpa, Req, sample.payload)) |value| {
                    request = value;
                } else |_| {
                    var parsed: Ros2Header = undefined;
                    request = decodeWithHeader(self.gpa, Req, sample.payload, &parsed) catch continue;
                    header = parsed;
                }
                defer cdr.freeDecoded(Req, &request, self.gpa);
                const response = self.handler(self.context, &request);
                const payload = if (header) |reply_header|
                    try encodeWithHeader(self.gpa, reply_header, response)
                else
                    try encodePlain(self.gpa, response);
                defer self.gpa.free(payload);
                try self.reply_writer.writeWithParams(payload, .{
                    .related_sample_identity = sample.sample_identity,
                });
                return true;
            }
            return false;
        }

        pub fn deinit(self: *Self) void {
            self.participant.destroyWriter(self.reply_writer);
            self.participant.destroyReader(self.request_reader);
        }
    };
}

test "ROS 2 service dialects: CycloneDDS header and FastDDS bare body" {
    const gpa = std.testing.allocator;
    const Req = struct { a: i64, b: i64 };
    const header: Ros2Header = .{ .guid = 0x1122334455667788, .seq = 7 };
    const payload = try encodeWithHeader(gpa, header, Req{ .a = 2, .b = 3 });
    defer gpa.free(payload);
    // A bare decode consumes the header as body fields and leaves 16 bytes,
    // which is exactly how the server tells the dialects apart.
    try std.testing.expectError(error.TypeMismatch, decodePlainExact(gpa, Req, payload));
    var parsed: Ros2Header = undefined;
    const value = try decodeWithHeader(gpa, Req, payload, &parsed);
    try std.testing.expectEqual(header.guid, parsed.guid);
    try std.testing.expectEqual(header.seq, parsed.seq);
    try std.testing.expectEqual(@as(i64, 2), value.a);
    try std.testing.expectEqual(@as(i64, 3), value.b);

    const plain = try encodePlain(gpa, Req{ .a = 4, .b = 5 });
    defer gpa.free(plain);
    const bare = try decodePlainExact(gpa, Req, plain);
    try std.testing.expectEqual(@as(i64, 4), bare.a);
    try std.testing.expectEqual(@as(i64, 5), bare.b);
    var unused: Ros2Header = undefined;
    try std.testing.expectError(error.EndOfBuffer, decodeWithHeader(gpa, Req, plain, &unused));
}
