//! Typed ROS 2 services over ddsz.
//!
//! A service named `/add_two_ints` uses the hidden DDS topics
//! `rq/add_two_intsRequest` and `rr/add_two_intsReply`, with type names
//! `pkg::srv::dds_::Name_Request_` / `_Response_`. Three wire mappings are
//! supported, mirroring the Rust `ros2-client`:
//!
//! * `enhanced` - bare request/response body; the reply carries the request's
//!   RTPS SampleIdentity as `related_sample_identity` (Fast DDS default).
//! * `cyclone` - a 16-byte `{guid, seq}` header prefixes both messages
//!   (CycloneDDS).
//! * `basic` - the DDS-RPC `RequestHeader`/`ReplyHeader` prefix the body
//!   (RTI Connext "basic" mode).
//!
//! Servers can use `auto` to detect the mapping per request.
const std = @import("std");
const ddsz = @import("ddsz");
const qos = @import("qos.zig");

const rpc = ddsz.dds.rpc;
const types = ddsz.rtps.types;
const LocalReader = ddsz.dds.participant.LocalReader;
const LocalWriter = ddsz.dds.participant.LocalWriter;

pub const RequestId = rpc.RequestId;
pub const RmwRequestId = RequestId;

pub const ServiceMapping = enum {
    /// Detect the peer mapping per request (server only).
    auto,
    /// DDS-RPC Basic mapping with an inline RequestHeader/ReplyHeader.
    basic,
    /// Bare body plus `related_sample_identity` (Fast DDS ROS 2 default).
    enhanced,
    /// CycloneDDS `{guid, seq}` service header.
    cyclone,
};

pub const ClientOptions = struct {
    mapping: ServiceMapping = .enhanced,
    request_qos: qos.QosProfile = qos.services,
    response_qos: qos.QosProfile = qos.services,
};

pub const ServerOptions = struct {
    mapping: ServiceMapping = .auto,
    request_qos: qos.QosProfile = qos.services,
    response_qos: qos.QosProfile = qos.services,
};

fn lowerGuid(guid: types.Guid) u64 {
    const bytes = guid.toBytes();
    return std.mem.readInt(u64, bytes[8..16], .little);
}

fn cycloneRequestId(writer_guid: types.Guid, header: rpc.Ros2Header) RequestId {
    return rpc.cycloneRequestId(writer_guid, header);
}

fn pump(participant: *ddsz.Participant) !void {
    if (participant.reactorRunning()) {
        // Drain user data on the application thread, but leave control-plane
        // processing to the reactor.
        _ = participant.pollUserData();
        const ts = std.os.linux.timespec{ .sec = 0, .nsec = 200_000 };
        _ = std.os.linux.nanosleep(&ts, null);
    } else {
        try participant.step(1);
    }
}

fn deadlineFor(timeout_ms: i32) i64 {
    if (timeout_ms < 0) return std.math.maxInt(i64);
    return types.monotonicNanos() +| @as(i64, timeout_ms) * std.time.ns_per_ms;
}

/// Client end of a ROS 2 service.
pub fn Client(comptime Req: type, comptime Resp: type) type {
    return struct {
        const Self = @This();

        /// One received reply together with the request it answers.
        pub const Response = struct {
            request_id: RequestId,
            value: Resp,

            /// Release variable-length fields owned by `value`.
            pub fn deinit(self: *Response, gpa: std.mem.Allocator) void {
                ddsz.cdr.freeDecoded(Resp, &self.value, gpa);
                self.* = undefined;
            }
        };

        gpa: std.mem.Allocator,
        participant: *ddsz.Participant,
        request_writer: *LocalWriter,
        reply_reader: *LocalReader,
        mapping: ServiceMapping,
        client_guid: u64 = 0,
        next_seq: i64 = 1,

        pub fn init(
            participant: *ddsz.Participant,
            request_topic: []const u8,
            reply_topic: []const u8,
            request_type: []const u8,
            reply_type: []const u8,
            options: ClientOptions,
        ) !Self {
            if (options.mapping == .auto) return error.InvalidServiceMapping;
            const request_writer = try participant.createWriter(request_topic, request_type, .{
                .qos = options.request_qos.toWriterQos(),
            });
            errdefer participant.destroyWriter(request_writer);
            const reply_reader = try participant.createReader(reply_topic, reply_type, .{
                .qos = options.response_qos.toReaderQos(),
            });
            errdefer participant.destroyReader(reply_reader);
            return .{
                .gpa = participant.gpa,
                .participant = participant,
                .request_writer = request_writer,
                .reply_reader = reply_reader,
                .mapping = options.mapping,
                .client_guid = if (options.mapping == .cyclone) lowerGuid(request_writer.guid) else 0,
            };
        }

        /// Wait until both the request writer and reply reader are matched to
        /// a server.
        pub fn waitForServer(self: *Self, timeout_ms: i32) !void {
            const deadline = deadlineFor(timeout_ms);
            while (types.monotonicNanos() < deadline) {
                if (self.request_writer.matchedCount() > 0 and self.reply_reader.matchedCount() > 0) return;
                try pump(self.participant);
            }
            return error.Timeout;
        }

        /// Send one request and return the identity used to match its reply.
        pub fn sendRequest(self: *Self, request: Req) !RequestId {
            return switch (self.mapping) {
                .basic => self.sendBasic(request),
                .enhanced => blk: {
                    const payload = try rpc.encodePlain(self.gpa, request);
                    defer self.gpa.free(payload);
                    break :blk .{ .identity = try self.request_writer.writeWithIdentity(payload) };
                },
                .cyclone => blk: {
                    const header: rpc.Ros2Header = .{ .guid = self.client_guid, .seq = self.next_seq };
                    self.next_seq +%= 1;
                    const payload = try rpc.encodeWithHeader(self.gpa, header, request);
                    defer self.gpa.free(payload);
                    try self.request_writer.write(payload);
                    break :blk cycloneRequestId(self.request_writer.guid, header);
                },
                .auto => unreachable,
            };
        }

        fn sendBasic(self: *Self, request: Req) !RequestId {
            const identity = types.SampleIdentity{
                .writer_guid = self.request_writer.guid,
                .sequence_number = types.SequenceNumber.fromI64(self.next_seq),
            };
            self.next_seq +%= 1;
            const payload = try rpc.encodeRequest(self.gpa, .{
                .request_id = identity,
                .instance_name = "",
            }, request);
            defer self.gpa.free(payload);
            try self.request_writer.writeWithParams(payload, .{
                .related_sample_identity = identity,
            });
            return .{ .identity = identity };
        }

        /// Take one queued reply without waiting.
        pub fn receiveResponse(self: *Self) !?Response {
            const sample = self.reply_reader.take(self.gpa) orelse return null;
            defer self.gpa.free(sample.payload);
            return switch (self.mapping) {
                .basic => blk: {
                    const decoded = rpc.decodeReply(self.gpa, Resp, sample.payload) catch return null;
                    // The header is plain data; only the body is owned.
                    break :blk .{
                        .request_id = .{ .identity = decoded.header.related_request_id },
                        .value = decoded.body,
                    };
                },
                .enhanced => blk: {
                    const value = rpc.decodePlainExact(self.gpa, Resp, sample.payload) catch return null;
                    break :blk .{
                        .request_id = .{ .identity = sample.related_sample_identity },
                        .value = value,
                    };
                },
                .cyclone => blk: {
                    var header: rpc.Ros2Header = undefined;
                    const value = rpc.decodeWithHeader(self.gpa, Resp, sample.payload, &header) catch return null;
                    break :blk .{
                        .request_id = cycloneRequestId(self.request_writer.guid, header),
                        .value = value,
                    };
                },
                .auto => unreachable,
            };
        }

        /// Time to wait for one response before retrying a request.
        const retry_interval_ns = 1 * std.time.ns_per_s;
        /// Maximum number of request transmissions per `call`.
        const max_attempts = 3;

        /// Send one request and wait for its matching reply.
        ///
        /// A reliable writer can lose a request written before the server's
        /// reader finished matching, so `call` retransmits with a new request
        /// id up to three times (the Rust ros2-client does the same). Replies
        /// to any attempt are accepted. Callers that must not repeat a
        /// request should use `sendRequest`/`receiveResponse` directly.
        pub fn call(self: *Self, request: Req, timeout_ms: i32) !Resp {
            const deadline = deadlineFor(timeout_ms);
            try self.waitForServer(timeout_ms);
            var request_ids: [max_attempts]RequestId = undefined;
            var sent: usize = 0;
            while (sent < max_attempts and types.monotonicNanos() < deadline) : (sent += 1) {
                // A peer can miss the original SEDP announcement when the
                // endpoint is created during discovery. Re-announce both
                // directions before each transmission.
                self.participant.reannounceWriter(self.request_writer);
                self.participant.reannounceReader(self.reply_reader);
                request_ids[sent] = try self.sendRequest(request);
                const attempt_deadline = @min(
                    deadline,
                    types.monotonicNanos() + retry_interval_ns,
                );
                while (types.monotonicNanos() < attempt_deadline) {
                    try pump(self.participant);
                    if (try self.receiveResponse()) |reply| {
                        for (request_ids[0 .. sent + 1]) |request_id| {
                            if (reply.request_id.eql(request_id)) return reply.value;
                        }
                        var discarded = reply;
                        discarded.deinit(self.gpa);
                    }
                }
            }
            return error.Timeout;
        }

        pub fn deinit(self: *Self) void {
            self.participant.destroyReader(self.reply_reader);
            self.participant.destroyWriter(self.request_writer);
            self.* = undefined;
        }
    };
}

/// Server end of a ROS 2 service.
pub fn Server(comptime Req: type, comptime Resp: type) type {
    return struct {
        const Self = @This();
        pub const Handler = *const fn (context: ?*anyopaque, request: *const Req) Resp;

        /// One received request together with the identity its reply carries.
        pub const Request = struct {
            request_id: RequestId,
            value: Req,

            pub fn deinit(self: *Request, gpa: std.mem.Allocator) void {
                ddsz.cdr.freeDecoded(Req, &self.value, gpa);
                self.* = undefined;
            }
        };

        gpa: std.mem.Allocator,
        participant: *ddsz.Participant,
        request_reader: *LocalReader,
        reply_writer: *LocalWriter,
        mapping: ServiceMapping,

        pub fn init(
            participant: *ddsz.Participant,
            request_topic: []const u8,
            reply_topic: []const u8,
            request_type: []const u8,
            reply_type: []const u8,
            options: ServerOptions,
        ) !Self {
            const request_reader = try participant.createReader(request_topic, request_type, .{
                .qos = options.request_qos.toReaderQos(),
            });
            errdefer participant.destroyReader(request_reader);
            const reply_writer = try participant.createWriter(reply_topic, reply_type, .{
                .qos = options.response_qos.toWriterQos(),
            });
            errdefer participant.destroyWriter(reply_writer);
            return .{
                .gpa = participant.gpa,
                .participant = participant,
                .request_reader = request_reader,
                .reply_writer = reply_writer,
                .mapping = options.mapping,
            };
        }

        /// Take one queued request without waiting.
        pub fn receiveRequest(self: *Self) !?Request {
            const sample = self.request_reader.take(self.gpa) orelse return null;
            defer self.gpa.free(sample.payload);
            switch (self.mapping) {
                .basic => return self.receiveBasic(sample.payload),
                .enhanced => {
                    const value = (try self.decodePlainValue(sample.payload)) orelse return null;
                    return .{
                        .request_id = .{ .identity = sample.sample_identity },
                        .value = value,
                    };
                },
                .cyclone => return self.receiveCyclone(sample.writer_guid, sample.payload),
                .auto => {
                    if (try self.decodePlainValue(sample.payload)) |value| {
                        return .{
                            .request_id = .{ .identity = sample.sample_identity },
                            .value = value,
                        };
                    }
                    return self.receiveCyclone(sample.writer_guid, sample.payload);
                },
            }
        }

        fn receiveBasic(self: *Self, payload: []const u8) !?Request {
            const decoded = rpc.decodeRequest(self.gpa, Req, payload) catch return null;
            defer self.gpa.free(decoded.header.instance_name);
            return .{
                .request_id = .{ .identity = decoded.header.request_id },
                .value = decoded.body,
            };
        }

        /// Decode a bare request body. Returns null when the payload is not a
        /// plain body (for example a CycloneDDS header-prefixed message).
        fn decodePlainValue(self: *Self, payload: []const u8) !?Req {
            return rpc.decodePlainExact(self.gpa, Req, payload) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
        }

        fn receiveCyclone(self: *Self, writer_guid: types.Guid, payload: []const u8) !?Request {
            var header: rpc.Ros2Header = undefined;
            const value = rpc.decodeWithHeader(self.gpa, Req, payload, &header) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
            return .{
                .request_id = cycloneRequestId(writer_guid, header),
                .value = value,
            };
        }

        /// Send the reply for `request_id`.
        pub fn sendResponse(self: *Self, request_id: RequestId, response: Resp) !void {
            // A freshly created client may not have its reply reader matched
            // yet. Give SEDP a brief window so the response is not written
            // into a void.
            if (self.reply_writer.matchedCount() == 0) {
                const deadline = types.monotonicNanos() + 100 * std.time.ns_per_ms;
                while (types.monotonicNanos() < deadline and self.reply_writer.matchedCount() == 0) {
                    try pump(self.participant);
                }
            }
            if (request_id.cyclone_guid) |guid| {
                const header: rpc.Ros2Header = .{
                    .guid = guid,
                    .seq = request_id.sequenceNumber(),
                };
                const payload = try rpc.encodeWithHeader(self.gpa, header, response);
                defer self.gpa.free(payload);
                try self.reply_writer.writeWithParams(payload, .{
                    .related_sample_identity = request_id.identity,
                });
            } else if (self.mapping == .basic) {
                const payload = try rpc.encodeReply(self.gpa, .{
                    .related_request_id = request_id.identity,
                    .remote_ex = .ok,
                }, response);
                defer self.gpa.free(payload);
                try self.reply_writer.writeWithParams(payload, .{
                    .related_sample_identity = request_id.identity,
                });
            } else {
                const payload = try rpc.encodePlain(self.gpa, response);
                defer self.gpa.free(payload);
                try self.reply_writer.writeWithParams(payload, .{
                    .related_sample_identity = request_id.identity,
                });
            }
        }

        /// Process at most one request, invoking `handler` and sending its
        /// reply. Returns false on timeout.
        pub fn serve(
            self: *Self,
            timeout_ms: i32,
            context: ?*anyopaque,
            handler: Handler,
        ) !bool {
            const deadline = deadlineFor(timeout_ms);
            while (types.monotonicNanos() < deadline) {
                try pump(self.participant);
                var request = (try self.receiveRequest()) orelse continue;
                defer request.deinit(self.gpa);
                const response = handler(context, &request.value);
                try self.sendResponse(request.request_id, response);
                return true;
            }
            return false;
        }

        pub fn deinit(self: *Self) void {
            self.participant.destroyWriter(self.reply_writer);
            self.participant.destroyReader(self.request_reader);
            self.* = undefined;
        }
    };
}

test "service mappings round trip through the wire helpers" {
    const gpa = std.testing.allocator;
    const Req = struct { a: i64, b: i64 };
    const Rep = struct { sum: i64 };

    // Enhanced: bare body.
    const plain = try rpc.encodePlain(gpa, Req{ .a = 2, .b = 3 });
    defer gpa.free(plain);
    const decoded_plain = try rpc.decodePlainExact(gpa, Req, plain);
    try std.testing.expectEqual(@as(i64, 2), decoded_plain.a);

    // Cyclone: header + body.
    const header: rpc.Ros2Header = .{ .guid = 0x0123456789abcdef, .seq = 9 };
    const prefixed = try rpc.encodeWithHeader(gpa, header, Req{ .a = 4, .b = 5 });
    defer gpa.free(prefixed);
    var parsed_header: rpc.Ros2Header = undefined;
    const decoded_prefixed = try rpc.decodeWithHeader(gpa, Req, prefixed, &parsed_header);
    try std.testing.expectEqual(header.guid, parsed_header.guid);
    try std.testing.expectEqual(@as(i64, 4), decoded_prefixed.a);

    // Basic: DDS-RPC RequestHeader + ReplyHeader.
    const identity = types.SampleIdentity{
        .writer_guid = types.Guid.fromBytes(.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }),
        .sequence_number = types.SequenceNumber.fromI64(11),
    };
    const basic = try rpc.encodeRequest(gpa, .{ .request_id = identity, .instance_name = "" }, Req{ .a = 6, .b = 7 });
    defer gpa.free(basic);
    var decoded_basic = try rpc.decodeRequest(gpa, Req, basic);
    defer decoded_basic.deinit(gpa);
    try std.testing.expectEqual(@as(i64, 6), decoded_basic.body.a);

    const reply = try rpc.encodeReply(gpa, .{ .related_request_id = identity, .remote_ex = .ok }, Rep{ .sum = 13 });
    defer gpa.free(reply);
    var decoded_reply = try rpc.decodeReply(gpa, Rep, reply);
    defer decoded_reply.deinit(gpa);
    try std.testing.expectEqual(@as(i64, 13), decoded_reply.body.sum);
    try std.testing.expect(decoded_reply.header.related_request_id.eql(identity));
}
