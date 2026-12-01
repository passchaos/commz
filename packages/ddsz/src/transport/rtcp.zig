//! FastDDS RTCP control protocol.
//!
//! FastDDS multiplexes RTPS traffic and transport control messages over one
//! TCP connection. Every frame starts with a 14-byte `TCPHeader`:
//!
//! ```text
//! "RTCP" | length:u32 | crc:u32 | logical_port:u16
//! ```
//!
//! `length` is the total frame size including the header and the CRC is the
//! wrapping 32-bit sum of the body bytes. A `logical_port` of zero marks a
//! control message; any other value identifies the receiving endpoint and
//! the body is a plain RTPS message.
//!
//! Control messages carry a 16-byte `TCPControlMsgHeader` (kind, flags,
//! body length, 12-byte transaction id), an optional `ResponseCode`, and an
//! optional CDR payload preceded by a 2-byte encapsulation id and a 32-bit
//! payload length. The payload itself starts with the regular 4-byte CDR
//! encapsulation header, so the encapsulation id appears twice on the wire;
//! that duplication is how FastDDS writes and reads it.
//!
//! Reference: FastDDS 2.6.11 `RTCPHeader.h`, `RTCPMessageManager.cpp` and
//! `TCPControlMessage.idl`. The unit tests below use byte vectors generated
//! by FastDDS's own serializers.

const std = @import("std");
const cdr = @import("../cdr.zig");

pub const tcp_header_size: usize = 14;
pub const control_header_size: usize = 16;
pub const payload_prefix_size: usize = 6;
pub const response_code_size: usize = 4;
pub const magic = "RTCP";

pub const Error = error{
    EndOfBuffer,
    InvalidFrame,
    OutOfMemory,
} || cdr.Error;

pub const Header = struct {
    length: u32,
    crc: u32,
    logical_port: u16,

    pub fn decode(bytes: []const u8) ?Header {
        if (bytes.len < tcp_header_size) return null;
        if (!std.mem.eql(u8, bytes[0..4], magic)) return null;
        return .{
            .length = std.mem.readInt(u32, bytes[4..8], .little),
            .crc = std.mem.readInt(u32, bytes[8..12], .little),
            .logical_port = std.mem.readInt(u16, bytes[12..14], .little),
        };
    }

    pub fn encode(self: Header, out: *[tcp_header_size]u8) void {
        @memcpy(out[0..4], magic);
        std.mem.writeInt(u32, out[4..8], self.length, .little);
        std.mem.writeInt(u32, out[8..12], self.crc, .little);
        std.mem.writeInt(u16, out[12..14], self.logical_port, .little);
    }
};

/// Wrapping byte sum used by FastDDS for the header CRC.
pub fn checksum(bytes: []const u8) u32 {
    var crc: u32 = 0;
    for (bytes) |byte| crc +%= byte;
    return crc;
}

pub const Kind = enum(u8) {
    bind_request = 0xD1,
    bind_response = 0xE1,
    open_logical_port_request = 0xD2,
    open_logical_port_response = 0xE2,
    check_logical_port_request = 0xD3,
    check_logical_port_response = 0xE3,
    keep_alive_request = 0xD4,
    keep_alive_response = 0xE4,
    logical_port_is_closed_request = 0xD5,
    unbind_connection_request = 0xD6,

    pub fn isRequest(self: Kind) bool {
        return switch (self) {
            .bind_request,
            .open_logical_port_request,
            .check_logical_port_request,
            .keep_alive_request,
            .logical_port_is_closed_request,
            .unbind_connection_request,
            => true,
            else => false,
        };
    }

    /// FastDDS sets the response bit for requests whose reply the peer waits
    /// on. LOGICAL_PORT_IS_CLOSED and UNBIND never expect one.
    pub fn requiresResponse(self: Kind) bool {
        return switch (self) {
            .bind_request,
            .open_logical_port_request,
            .check_logical_port_request,
            .keep_alive_request,
            => true,
            else => false,
        };
    }
};

pub const ResponseCode = enum(u32) {
    ok = 0,
    bad_request = 1,
    existing_connection = 2,
    invalid_port = 3,
    unknown_locator = 4,
    incompatible_version = 5,
    server_error = 6,
};

pub const Locator = struct {
    kind: i32 = 0,
    port: u32 = 0,
    address: [16]u8 = [_]u8{0} ** 16,

    pub fn write(self: Locator, enc: *cdr.Encoder) Error!void {
        try enc.writeI32(self.kind);
        try enc.writeU32(self.port);
        try enc.writeRaw(&self.address);
    }

    pub fn read(dec: *cdr.Decoder) Error!Locator {
        return .{
            .kind = try dec.readI32(),
            .port = try dec.readU32(),
            .address = (try dec.readRaw(16))[0..16].*,
        };
    }

    pub fn physicalPort(self: Locator) u16 {
        return @truncate(self.port);
    }

    pub fn logicalPort(self: Locator) u16 {
        return @truncate(self.port >> 16);
    }

    pub fn withPorts(kind: i32, physical: u16, logical: u16, address: [16]u8) Locator {
        return .{
            .kind = kind,
            .port = (@as(u32, logical) << 16) | physical,
            .address = address,
        };
    }
};

pub const ControlHeader = struct {
    kind: Kind,
    flags: u8,
    /// Length of the control message body (header plus optional response and
    /// payload), excluding the 14-byte TCP header.
    length: u16,
    transaction: [12]u8 = [_]u8{0} ** 12,
};

pub const Control = struct {
    header: ControlHeader,
    response: ?ResponseCode = null,
    /// CDR payload including its 4-byte encapsulation header.
    payload: []const u8 = &.{},
};

pub fn parseControl(body: []const u8) ?Control {
    if (body.len < control_header_size) return null;
    const kind = std.enums.fromInt(Kind, body[0]) orelse return null;
    const length = std.mem.readInt(u16, body[2..4], .little);
    if (length < control_header_size or length > body.len) return null;
    var transaction: [12]u8 = undefined;
    @memcpy(&transaction, body[4..16]);
    const header = ControlHeader{ .kind = kind, .flags = body[1], .length = length, .transaction = transaction };

    var offset: usize = control_header_size;
    var response: ?ResponseCode = null;
    // Requests that carry a payload do not have a response code. Responses
    // and the check/keep-alive requests with a status always do, and the
    // remaining bytes distinguish the two layouts.
    const has_response = switch (kind) {
        .bind_response,
        .open_logical_port_response,
        .check_logical_port_response,
        .keep_alive_response,
        => true,
        else => false,
    };
    if (has_response) {
        if (offset + response_code_size > length) return null;
        const code = std.mem.readInt(u32, body[offset..][0..4], .little);
        response = std.enums.fromInt(ResponseCode, code);
        offset += response_code_size;
    }
    if (offset + payload_prefix_size <= length) {
        const payload_len = std.mem.readInt(u32, body[offset + 2 ..][0..4], .little);
        if (offset + payload_prefix_size + payload_len > length) return null;
        return .{
            .header = header,
            .response = response,
            .payload = body[offset + payload_prefix_size ..][0..payload_len],
        };
    }
    return .{ .header = header, .response = response };
}

/// Append a complete RTCP control frame to `out`.
pub fn appendControlFrame(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    kind: Kind,
    transaction: [12]u8,
    response: ?ResponseCode,
    payload: []const u8,
) Error!void {
    const has_response = response != null;
    const has_payload = payload.len != 0;
    const body_len: u16 = @intCast(control_header_size +
        (if (has_response) response_code_size else 0) +
        (if (has_payload) payload_prefix_size + payload.len else 0));

    const frame_start = out.items.len;
    try out.resize(gpa, frame_start + tcp_header_size + control_header_size);
    var header_bytes: [tcp_header_size]u8 = undefined;
    const frame_header = Header{
        .length = @as(u32, body_len) + @as(u32, tcp_header_size),
        .crc = 0,
        .logical_port = 0,
    };
    frame_header.encode(&header_bytes);
    @memcpy(out.items[frame_start..][0..tcp_header_size], &header_bytes);

    const control_start = frame_start + tcp_header_size;
    out.items[control_start] = @intFromEnum(kind);
    out.items[control_start + 1] = flagsFor(kind, has_payload);
    std.mem.writeInt(u16, out.items[control_start + 2 ..][0..2], body_len, .little);
    @memcpy(out.items[control_start + 4 ..][0..12], &transaction);

    if (response) |code| {
        try out.appendNTimes(gpa, 0, response_code_size);
        std.mem.writeInt(u32, out.items[out.items.len - 4 ..][0..4], @intFromEnum(code), .little);
    }
    if (has_payload) {
        try out.appendNTimes(gpa, 0, payload_prefix_size);
        const prefix = out.items[out.items.len - payload_prefix_size ..];
        std.mem.writeInt(u16, prefix[0..2], 1, .little); // CDR_LE
        std.mem.writeInt(u32, prefix[2..6], @intCast(payload.len), .little);
        try out.appendSlice(gpa, payload);
    }

    const body = out.items[control_start..];
    const crc = checksum(body);
    std.mem.writeInt(u32, out.items[frame_start + 8 ..][0..4], crc, .little);
}

fn flagsFor(kind: Kind, has_payload: bool) u8 {
    // Bit 1: little-endian CDR. Bit 2: payload present. Bit 3: response
    // required. FastDDS overrides the endianness bit to little-endian for
    // every control message it sends.
    var flags: u8 = 0x02;
    if (has_payload) flags |= 0x04;
    if (kind.requiresResponse()) flags |= 0x08;
    return flags;
}

/// Append a complete RTCP data frame (RTPS message body) to `out`.
pub fn appendDataFrame(
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    logical_port: u16,
    message: []const u8,
) Error!void {
    const start = out.items.len;
    try out.resize(gpa, start + tcp_header_size);
    var header_bytes: [tcp_header_size]u8 = undefined;
    const frame_header = Header{
        .length = @intCast(message.len + tcp_header_size),
        .crc = checksum(message),
        .logical_port = logical_port,
    };
    frame_header.encode(&header_bytes);
    @memcpy(out.items[start..][0..tcp_header_size], &header_bytes);
    try out.appendSlice(gpa, message);
}

// -- CDR payloads -----------------------------------------------------------

pub const ConnectionRequest = struct {
    protocol_version: [2]u8 = .{ 1, 0 },
    vendor_id: [2]u8 = .{ 0x01, 0x0f },
    locator: Locator = .{},
};

pub fn encodeConnectionRequest(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), request: ConnectionRequest) Error!void {
    var enc = try cdr.beginEncapsulated(gpa, buf, .cdr_le);
    try enc.writeRaw(&request.protocol_version);
    try enc.writeRaw(&request.vendor_id);
    try request.locator.write(&enc);
}

pub fn decodeConnectionRequest(payload: []const u8) Error!ConnectionRequest {
    const enc = try cdr.parseEncapsulation(payload);
    var dec = cdr.Decoder.init(payload[cdr.ENCAPSULATION_SIZE..], enc.representation.endian());
    const protocol = (try dec.readRaw(2))[0..2].*;
    const vendor = (try dec.readRaw(2))[0..2].*;
    return .{
        .protocol_version = protocol,
        .vendor_id = vendor,
        .locator = try Locator.read(&dec),
    };
}

pub fn encodeBindConnectionResponse(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), locator: Locator) Error!void {
    var enc = try cdr.beginEncapsulated(gpa, buf, .cdr_le);
    try locator.write(&enc);
}

pub fn decodeBindConnectionResponse(payload: []const u8) Error!Locator {
    const enc = try cdr.parseEncapsulation(payload);
    var dec = cdr.Decoder.init(payload[cdr.ENCAPSULATION_SIZE..], enc.representation.endian());
    return Locator.read(&dec);
}

pub fn encodeLogicalPort(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), port: u16) Error!void {
    var enc = try cdr.beginEncapsulated(gpa, buf, .cdr_le);
    try enc.writeU16(port);
}

pub fn decodeLogicalPort(payload: []const u8) Error!u16 {
    const enc = try cdr.parseEncapsulation(payload);
    var dec = cdr.Decoder.init(payload[cdr.ENCAPSULATION_SIZE..], enc.representation.endian());
    return dec.readU16();
}

pub fn encodePortList(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), ports: []const u16) Error!void {
    var enc = try cdr.beginEncapsulated(gpa, buf, .cdr_le);
    try enc.writeU32(@intCast(ports.len));
    for (ports) |port| try enc.writeU16(port);
}

/// Decode a `sequence<uint16>` payload into `out`, returning the used slice.
pub fn decodePortList(payload: []const u8, out: []u16) Error![]u16 {
    const enc = try cdr.parseEncapsulation(payload);
    var dec = cdr.Decoder.init(payload[cdr.ENCAPSULATION_SIZE..], enc.representation.endian());
    const count = try dec.readU32();
    if (count > out.len) return error.InvalidFrame;
    var i: usize = 0;
    while (i < count) : (i += 1) out[i] = try dec.readU16();
    return out[0..count];
}

pub fn encodeKeepAlive(gpa: std.mem.Allocator, buf: *std.ArrayList(u8), locator: Locator) Error!void {
    var enc = try cdr.beginEncapsulated(gpa, buf, .cdr_le);
    try locator.write(&enc);
}

pub fn decodeKeepAlive(payload: []const u8) Error!Locator {
    const enc = try cdr.parseEncapsulation(payload);
    var dec = cdr.Decoder.init(payload[cdr.ENCAPSULATION_SIZE..], enc.representation.endian());
    return Locator.read(&dec);
}

// -- Tests ------------------------------------------------------------------

test "RTCP header round trip and checksum" {
    var bytes: [tcp_header_size]u8 = undefined;
    const header = Header{ .length = 42, .crc = checksum("hello"), .logical_port = 14911 };
    header.encode(&bytes);
    try std.testing.expectEqualSlices(u8, "RTCP", bytes[0..4]);
    const decoded = Header.decode(&bytes).?;
    try std.testing.expectEqual(@as(u32, 42), decoded.length);
    try std.testing.expectEqual(@as(u16, 14911), decoded.logical_port);
    try std.testing.expectEqual(checksum("hello"), decoded.crc);
    try std.testing.expect(Header.decode("RTPS") == null);
}

test "RTCP control frame round trip" {
    const gpa = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    try encodeLogicalPort(gpa, &payload, 14911);

    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(gpa);
    const transaction = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
    try appendControlFrame(gpa, &frame, .open_logical_port_request, transaction, null, payload.items);

    const header = Header.decode(frame.items).?;
    try std.testing.expectEqual(@as(u16, 0), header.logical_port);
    try std.testing.expectEqual(@as(u32, @intCast(frame.items.len)), header.length);
    const body = frame.items[tcp_header_size..];
    try std.testing.expectEqual(checksum(body), header.crc);
    try std.testing.expectEqual(@as(u16, @intCast(body.len)), std.mem.readInt(u16, body[2..4], .little));

    const control = parseControl(body).?;
    try std.testing.expectEqual(Kind.open_logical_port_request, control.header.kind);
    try std.testing.expectEqual(transaction, control.header.transaction);
    try std.testing.expect(control.response == null);
    try std.testing.expectEqual(@as(u16, 14911), try decodeLogicalPort(control.payload));
}

test "RTCP response frame carries response code and payload" {
    const gpa = std.testing.allocator;
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    try encodeBindConnectionResponse(gpa, &payload, Locator.withPorts(
        4,
        5000,
        0,
        .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 192, 168, 1, 2 },
    ));

    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(gpa);
    try appendControlFrame(gpa, &frame, .bind_response, [_]u8{0} ** 12, .ok, payload.items);

    const control = parseControl(frame.items[tcp_header_size..]).?;
    try std.testing.expectEqual(Kind.bind_response, control.header.kind);
    try std.testing.expectEqual(ResponseCode.ok, control.response.?);
    const locator = try decodeBindConnectionResponse(control.payload);
    try std.testing.expectEqual(@as(i32, 4), locator.kind);
    try std.testing.expectEqual(@as(u16, 5000), locator.physicalPort());
    try std.testing.expectEqual(@as(u16, 0), locator.logicalPort());
    try std.testing.expectEqual([4]u8{ 192, 168, 1, 2 }, locator.address[12..16].*);
}

test "RTCP payloads match FastDDS serializer vectors" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);

    // ConnectionRequest_t with protocol 1.0, eProsima vendor id and a
    // TCPv4 locator (physical 5000, logical 14910, 127.0.0.1).
    var address = [_]u8{0} ** 16;
    address[12..16].* = .{ 127, 0, 0, 1 };
    try encodeConnectionRequest(gpa, &buf, .{
        .protocol_version = .{ 1, 0 },
        .vendor_id = .{ 0x01, 0x0f },
        .locator = Locator.withPorts(4, 5000, 14910, address),
    });
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x00, 0x01, 0x00, 0x00, // CDR_LE encapsulation
            0x01, 0x00, // protocol version
            0x01, 0x0f, // eProsima vendor id
            0x04, 0x00, 0x00, 0x00, // locator kind TCPv4
            0x88, 0x13, 0x3e, 0x3a, // port: physical 5000 | logical 14910
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x7f, 0x00, 0x00, 0x01,
        },
        buf.items,
    );
    const request = try decodeConnectionRequest(buf.items);
    try std.testing.expectEqual(@as(u16, 5000), request.locator.physicalPort());
    try std.testing.expectEqual(@as(u16, 14910), request.locator.logicalPort());

    buf.clearRetainingCapacity();
    try encodeLogicalPort(gpa, &buf, 14911);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x01, 0x00, 0x00, 0x3f, 0x3a }, buf.items);

    buf.clearRetainingCapacity();
    try encodePortList(gpa, &buf, &.{ 14910, 14911, 7 });
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x00, 0x01, 0x00, 0x00,
            0x03, 0x00, 0x00, 0x00,
            0x3e, 0x3a, 0x3f, 0x3a,
            0x07, 0x00,
        },
        buf.items,
    );
    var ports: [8]u16 = undefined;
    const decoded = try decodePortList(buf.items, &ports);
    try std.testing.expectEqualSlices(u16, &.{ 14910, 14911, 7 }, decoded);

    buf.clearRetainingCapacity();
    try encodeKeepAlive(gpa, &buf, Locator.withPorts(4, 5000, 14910, address));
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{
            0x00, 0x01, 0x00, 0x00,
            0x04, 0x00, 0x00, 0x00,
            0x88, 0x13, 0x3e, 0x3a,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            0x7f, 0x00, 0x00, 0x01,
        },
        buf.items,
    );
}

test "RTCP data frame matches FastDDS framing" {
    const gpa = std.testing.allocator;
    const rtps = [_]u8{ 'R', 'T', 'P', 'S', 2, 5, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(gpa);
    try appendDataFrame(gpa, &frame, 14911, &rtps);
    try std.testing.expectEqual(@as(usize, tcp_header_size + rtps.len), frame.items.len);
    const header = Header.decode(frame.items).?;
    try std.testing.expectEqual(@as(u32, @intCast(frame.items.len)), header.length);
    try std.testing.expectEqual(@as(u16, 14911), header.logical_port);
    try std.testing.expectEqual(checksum(&rtps), header.crc);
    try std.testing.expectEqualSlices(u8, &rtps, frame.items[tcp_header_size..]);
}
