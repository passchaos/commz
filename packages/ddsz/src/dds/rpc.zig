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

/// Identity of one service request, independent of the wire mapping.
///
/// `identity` is the request writer's full RTPS SampleIdentity. For the
/// CycloneDDS mapping only the lower eight GUID bytes travel in the service
/// header, so `cyclone_guid` records that value; the full GUID is reassembled
/// from the incoming sample when the request is received.
pub const RequestId = struct {
    identity: types.SampleIdentity,
    cyclone_guid: ?u64 = null,

    pub fn eql(a: RequestId, b: RequestId) bool {
        if (a.cyclone_guid != null or b.cyclone_guid != null) {
            if (a.cyclone_guid == null or b.cyclone_guid == null) return false;
            return a.cyclone_guid.? == b.cyclone_guid.? and
                a.identity.sequence_number.eql(b.identity.sequence_number);
        }
        return a.identity.eql(b.identity);
    }

    pub fn sequenceNumber(self: RequestId) i64 {
        return self.identity.sequence_number.toI64();
    }

    pub fn writerGuid(self: RequestId) types.Guid {
        return self.identity.writer_guid;
    }
};

pub fn cycloneRequestId(writer_guid: types.Guid, header: Ros2Header) RequestId {
    // CycloneDDS carries only the lower eight GUID bytes in its header; the
    // upper eight come from the request writer's actual GUID (the incoming
    // sample on the server, local state on the client).
    var bytes = writer_guid.toBytes();
    std.mem.writeInt(u64, bytes[8..16], header.guid, .little);
    return .{
        .identity = .{
            .writer_guid = types.Guid.fromBytes(bytes),
            .sequence_number = types.SequenceNumber.fromI64(header.seq),
        },
        .cyclone_guid = header.guid,
    };
}

pub fn ros2WriterOptions(options: Ros2Options) participant_mod.WriterOptions {
    return .{ .qos = .{
        .reliability = .{ .kind = options.reliability },
        .history = .{ .kind = .keep_last, .depth = options.history_depth },
    } };
}

pub fn ros2ReaderOptions(options: Ros2Options) participant_mod.ReaderOptions {
    return .{ .qos = .{
        .reliability = .{ .kind = options.reliability },
        .history = .{ .kind = .keep_last, .depth = options.history_depth },
    } };
}

pub fn encodePlain(gpa: std.mem.Allocator, value: anytype) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    _ = try cdr.beginEncapsulated(gpa, &buf, .cdr_le);
    var enc = cdr.Encoder.init(gpa, &buf, .little);
    try enc.write(value);
    return buf.toOwnedSlice(gpa);
}

pub fn encodeWithHeader(gpa: std.mem.Allocator, header: Ros2Header, value: anytype) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    _ = try cdr.beginEncapsulated(gpa, &buf, .cdr_le);
    var enc = cdr.Encoder.init(gpa, &buf, .little);
    try enc.writeU64(header.guid);
    try enc.writeI64(header.seq);
    try enc.write(value);
    return buf.toOwnedSlice(gpa);
}

pub fn ros2Decoder(payload: []const u8) !cdr.Decoder {
    const hdr = try cdr.parseEncapsulation(payload);
    if (payload.len < cdr.ENCAPSULATION_SIZE) return error.EndOfBuffer;
    return cdr.Decoder.initWithVersion(
        payload[cdr.ENCAPSULATION_SIZE..],
        hdr.representation.endian(),
        hdr.representation.version(),
    );
}

/// Decode a bare payload and require that it consumes every byte. A
/// CycloneDDS header-prefixed payload leaves at least 16 bytes, because the
/// bare decoder reads the header as the first body bytes. Up to three
/// trailing zero bytes are accepted as CDR end-of-body alignment padding.
pub fn decodePlainExact(gpa: std.mem.Allocator, comptime T: type, payload: []const u8) !T {
    var dec = try ros2Decoder(payload);
    var value = try cdr.decodeAlloc(&dec, T, gpa);
    errdefer cdr.freeDecoded(T, &value, gpa);
    if (dec.remaining() != 0) {
        const rest = dec.data[dec.pos..];
        if (rest.len >= 4) return error.TypeMismatch;
        for (rest) |byte| {
            if (byte != 0) return error.TypeMismatch;
        }
    }
    return value;
}

pub fn decodeWithHeader(gpa: std.mem.Allocator, comptime T: type, payload: []const u8, header: *Ros2Header) !T {
    var dec = try ros2Decoder(payload);
    header.* = .{ .guid = try dec.readU64(), .seq = try dec.readI64() };
    var value = try cdr.decodeAlloc(&dec, T, gpa);
    errdefer cdr.freeDecoded(T, &value, gpa);
    if (dec.remaining() != 0) {
        // CDR may append up to three zero bytes of end-of-body padding.
        const rest = dec.data[dec.pos..];
        if (rest.len >= 4) return error.TypeMismatch;
        for (rest) |byte| {
            if (byte != 0) return error.TypeMismatch;
        }
    }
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

        /// One received reply together with the request it answers.
        pub const ReceivedReply = struct {
            request_id: RequestId,
            value: Rep,

            pub fn deinit(self: *ReceivedReply, gpa: std.mem.Allocator) void {
                cdr.freeDecoded(Rep, &self.value, gpa);
                self.* = undefined;
            }
        };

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
                // CycloneDDS sends only the lower eight bytes of the request
                // writer's GUID, so derive the header value from the actual
                // writer instead of inventing an unrelated client id.
                .client_guid = if (options.dialect == .cyclonedds)
                    std.mem.readInt(u64, request_writer.guid.toBytes()[8..16], .little)
                else
                    0,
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

        /// Send one request and return its correlation identity.
        pub fn sendRequest(self: *Self, request: Req) !RequestId {
            return switch (self.dialect) {
                .fastdds => .{ .identity = try self.sendFastdds(request) },
                .cyclonedds => try self.sendCyclonedds(request),
            };
        }

        fn sendFastdds(self: *Self, request: Req) !types.SampleIdentity {
            const payload = try encodePlain(self.gpa, request);
            defer self.gpa.free(payload);
            return try self.request_writer.writeWithIdentity(payload);
        }

        fn sendCyclonedds(self: *Self, request: Req) !RequestId {
            const header: Ros2Header = .{ .guid = self.client_guid, .seq = self.next_seq };
            self.next_seq +%= 1;
            const payload = try encodeWithHeader(self.gpa, header, request);
            defer self.gpa.free(payload);
            try self.request_writer.write(payload);
            return cycloneRequestId(self.request_writer.guid, header);
        }

        /// Take one queued reply without waiting. The caller compares
        /// `reply.request_id` with the identity returned by `sendRequest`.
        pub fn receiveReply(self: *Self) !?ReceivedReply {
            const sample = self.reply_reader.take(self.gpa) orelse return null;
            defer self.gpa.free(sample.payload);
            return switch (self.dialect) {
                .fastdds => blk: {
                    const value = decodePlainExact(self.gpa, Rep, sample.payload) catch return null;
                    break :blk .{
                        .request_id = .{ .identity = sample.related_sample_identity },
                        .value = value,
                    };
                },
                .cyclonedds => blk: {
                    var header: Ros2Header = undefined;
                    const value = decodeWithHeader(self.gpa, Rep, sample.payload, &header) catch return null;
                    break :blk .{
                        .request_id = cycloneRequestId(self.request_writer.guid, header),
                        .value = value,
                    };
                },
            };
        }

        pub fn call(self: *Self, request: Req, timeout_ms: i32) !Rep {
            const deadline = deadlineFor(timeout_ms);
            try self.waitForServer(timeout_ms);
            const request_id = try self.sendRequest(request);
            while (types.monotonicNanos() < deadline) {
                try pump(self.participant);
                if (try self.receiveReply()) |reply| {
                    if (reply.request_id.eql(request_id)) return reply.value;
                    var discarded = reply;
                    discarded.deinit(self.gpa);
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

        /// One received request together with the identity its reply must
        /// carry.
        pub const ReceivedRequest = struct {
            request_id: RequestId,
            value: Req,

            pub fn deinit(self: *ReceivedRequest, gpa: std.mem.Allocator) void {
                cdr.freeDecoded(Req, &self.value, gpa);
                self.* = undefined;
            }
        };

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

        /// Take one queued request without waiting. The request dialect is
        /// detected from the payload: a bare body is FastDDS, a 16-byte
        /// `{guid, seq}` prefix is CycloneDDS. The returned request id records
        /// which mapping to echo when replying.
        pub fn tryTakeRequest(self: *Self) !?ReceivedRequest {
            const sample = self.request_reader.take(self.gpa) orelse return null;
            defer self.gpa.free(sample.payload);
            if (decodePlainExact(self.gpa, Req, sample.payload)) |value| {
                return .{
                    .request_id = .{ .identity = sample.sample_identity },
                    .value = value,
                };
            } else |_| {
                var header: Ros2Header = undefined;
                const value = decodeWithHeader(self.gpa, Req, sample.payload, &header) catch return null;
                return .{
                    .request_id = cycloneRequestId(sample.writer_guid, header),
                    .value = value,
                };
            }
        }

        /// Send the reply for `request_id` using the mapping the request used.
        pub fn sendResponse(self: *Self, request_id: RequestId, response: Rep) !void {
            if (request_id.cyclone_guid) |guid| {
                const header: Ros2Header = .{
                    .guid = guid,
                    .seq = request_id.sequenceNumber(),
                };
                const payload = try encodeWithHeader(self.gpa, header, response);
                defer self.gpa.free(payload);
                try self.reply_writer.writeWithParams(payload, .{
                    .related_sample_identity = request_id.identity,
                });
            } else {
                const payload = try encodePlain(self.gpa, response);
                defer self.gpa.free(payload);
                try self.reply_writer.writeWithParams(payload, .{
                    .related_sample_identity = request_id.identity,
                });
            }
        }

        /// Process at most one request. Returns false on timeout.
        pub fn serve(self: *Self, timeout_ms: i32) !bool {
            const deadline = deadlineFor(timeout_ms);
            while (types.monotonicNanos() < deadline) {
                try pump(self.participant);
                var request = (try self.tryTakeRequest()) orelse continue;
                defer request.deinit(self.gpa);
                const response = self.handler(self.context, &request.value);
                try self.sendResponse(request.request_id, response);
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

test "ROS 2 service payloads accept CDR end-of-body padding" {
    const gpa = std.testing.allocator;
    const Req = struct { names: []const cdr.Str };

    const plain = try encodePlain(gpa, Req{ .names = &.{.{ .value = "label" }} });
    defer gpa.free(plain);
    const decoded_plain = try decodePlainExact(gpa, Req, plain);
    defer cdr.freeDecoded(Req, &decoded_plain, gpa);
    try std.testing.expectEqual(@as(usize, 1), decoded_plain.names.len);
    try std.testing.expectEqualStrings("label", decoded_plain.names[0].value);

    const header: Ros2Header = .{ .guid = 0x0123456789abcdef, .seq = 3 };
    const prefixed = try encodeWithHeader(gpa, header, Req{ .names = &.{.{ .value = "label" }} });
    defer gpa.free(prefixed);
    var parsed: Ros2Header = undefined;
    const decoded_prefixed = try decodeWithHeader(gpa, Req, prefixed, &parsed);
    defer cdr.freeDecoded(Req, &decoded_prefixed, gpa);
    try std.testing.expectEqual(header.guid, parsed.guid);
    try std.testing.expectEqualStrings("label", decoded_prefixed.names[0].value);
}
