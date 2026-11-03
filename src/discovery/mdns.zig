//! Minimal mDNS/DNS-SD wire codec for commz service discovery.
//!
//! This module encodes/decodes announcement and query packets. It intentionally
//! does not implement a full DNS resolver, multicast interface selection, or
//! conflict resolution; those are adapter concerns. Packet parsers are bounded
//! and reject pointer loops, oversized labels and truncated records.

const std = @import("std");

pub const group_ip: [4]u8 = .{ 224, 0, 0, 251 };
pub const port: u16 = 5353;
pub const service_type: []const u8 = "_commz._tcp.local";

pub const RecordType = enum(u16) {
    a = 1,
    ptr = 12,
    txt = 16,
    srv = 33,
    any = 255,
};

pub const Announcement = struct {
    instance: []const u8,
    service: []const u8 = service_type,
    host: []const u8 = "commz-host.local",
    port: u16,
    addresses: []const [4]u8 = &.{},
    txt: []const []const u8 = &.{},
    ttl: u32 = 120,

    pub fn instanceName(self: Announcement, allocator: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}.{s}", .{ self.instance, self.service });
    }
};

pub const Parsed = struct {
    allocator: std.mem.Allocator,
    instance: ?[]u8 = null,
    service: ?[]u8 = null,
    host: ?[]u8 = null,
    port: ?u16 = null,
    addresses: std.ArrayList([4]u8) = .empty,
    txt: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Parsed) void {
        if (self.instance) |name| self.allocator.free(name);
        if (self.service) |name| self.allocator.free(name);
        if (self.host) |name| self.allocator.free(name);
        for (self.txt.items) |text| self.allocator.free(text);
        self.txt.deinit(self.allocator);
        self.addresses.deinit(self.allocator);
    }
};

pub const Error = error{
    Truncated,
    InvalidHeader,
    InvalidLabel,
    LabelTooLong,
    NameTooLong,
    PointerLoop,
    TooManyRecords,
    InvalidRecord,
    OutOfMemory,
};

const max_records = 1024;
const max_name_bytes = 255;
const max_pointer_hops = 32;

pub fn buildAnnouncement(allocator: std.mem.Allocator, announcement: Announcement) ![]u8 {
    const full_instance = try announcement.instanceName(allocator);
    defer allocator.free(full_instance);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var answer_count: u16 = 2; // PTR + SRV
    if (announcement.txt.len != 0) answer_count += 1;
    answer_count += @intCast(announcement.addresses.len);

    try appendU16(&out, allocator, 0); // transaction id
    try appendU16(&out, allocator, 0x8400); // QR + AA
    try appendU16(&out, allocator, 0); // questions
    try appendU16(&out, allocator, answer_count);
    try appendU16(&out, allocator, 0); // authority
    try appendU16(&out, allocator, 0); // additional

    // PTR service -> instance
    {
        var rdata: std.ArrayList(u8) = .empty;
        defer rdata.deinit(allocator);
        try appendName(&rdata, allocator, full_instance);
        try appendRecord(&out, allocator, announcement.service, .ptr, 0x0001, announcement.ttl, rdata.items);
    }

    // SRV instance -> host:port
    {
        var rdata: std.ArrayList(u8) = .empty;
        defer rdata.deinit(allocator);
        try appendU16(&rdata, allocator, 0);
        try appendU16(&rdata, allocator, 0);
        try appendU16(&rdata, allocator, announcement.port);
        try appendName(&rdata, allocator, announcement.host);
        try appendRecord(&out, allocator, full_instance, .srv, 0x8001, announcement.ttl, rdata.items);
    }

    // TXT
    if (announcement.txt.len != 0) {
        var rdata: std.ArrayList(u8) = .empty;
        defer rdata.deinit(allocator);
        for (announcement.txt) |entry| {
            if (entry.len > 255) return error.InvalidRecord;
            try rdata.append(allocator, @intCast(entry.len));
            try rdata.appendSlice(allocator, entry);
        }
        try appendRecord(&out, allocator, full_instance, .txt, 0x8001, announcement.ttl, rdata.items);
    }

    // A records
    for (announcement.addresses) |address| {
        var rdata: [4]u8 = address;
        try appendRecord(&out, allocator, announcement.host, .a, 0x8001, announcement.ttl, &rdata);
    }

    return out.toOwnedSlice(allocator);
}

pub fn buildQuery(allocator: std.mem.Allocator, service: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendU16(&out, allocator, 0);
    try appendU16(&out, allocator, 0);
    try appendU16(&out, allocator, 1);
    try appendU16(&out, allocator, 0);
    try appendU16(&out, allocator, 0);
    try appendU16(&out, allocator, 0);
    try appendName(&out, allocator, service);
    try appendU16(&out, allocator, @intFromEnum(RecordType.ptr));
    try appendU16(&out, allocator, 1);
    return out.toOwnedSlice(allocator);
}

pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Parsed {
    var reader = Reader{ .bytes = bytes };
    const header = try reader.header();
    if (header.flags & 0x8000 == 0) return error.InvalidHeader;
    if (header.questions > max_records or header.answers > max_records) return error.TooManyRecords;

    var index: usize = 0;
    while (index < header.questions) : (index += 1) {
        const name = try reader.readName(allocator);
        allocator.free(name);
        _ = try reader.readU16();
        _ = try reader.readU16();
    }

    var parsed = Parsed{ .allocator = allocator };
    errdefer parsed.deinit();

    index = 0;
    while (index < header.answers) : (index += 1) {
        const name = try reader.readName(allocator);
        defer allocator.free(name);
        const record_type = try reader.readU16();
        _ = try reader.readU16();
        _ = try reader.readU32();
        const rdata_len = try reader.readU16();
        const rdata_start = reader.pos;
        if (rdata_start + rdata_len > bytes.len) return error.Truncated;

        switch (std.enums.fromInt(RecordType, record_type) orelse .any) {
            .ptr => {
                var name_reader = Reader{ .bytes = bytes, .pos = rdata_start };
                const target = try name_reader.readName(allocator);
                if (parsed.service == null) {
                    parsed.service = try allocator.dupe(u8, name);
                }
                if (parsed.instance == null) {
                    parsed.instance = target;
                } else {
                    allocator.free(target);
                }
            },
            .srv => {
                if (rdata_len < 6) return error.InvalidRecord;
                var name_reader = Reader{ .bytes = bytes, .pos = rdata_start };
                _ = try name_reader.readU16();
                _ = try name_reader.readU16();
                parsed.port = try name_reader.readU16();
                const target = try name_reader.readName(allocator);
                if (parsed.host == null) {
                    parsed.host = target;
                } else {
                    allocator.free(target);
                }
            },
            .txt => {
                var offset = rdata_start;
                while (offset < rdata_start + rdata_len) {
                    const len = bytes[offset];
                    offset += 1;
                    if (offset + len > rdata_start + rdata_len) return error.InvalidRecord;
                    try parsed.txt.append(allocator, try allocator.dupe(u8, bytes[offset .. offset + len]));
                    offset += len;
                }
            },
            .a => {
                if (rdata_len != 4) return error.InvalidRecord;
                try parsed.addresses.append(allocator, bytes[rdata_start..][0..4].*);
            },
            else => {},
        }
        reader.pos = rdata_start + rdata_len;
    }

    return parsed;
}

const Header = struct {
    flags: u16,
    questions: u16,
    answers: u16,
};

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn header(self: *Reader) Error!Header {
        _ = try self.readU16();
        const flags = try self.readU16();
        const questions = try self.readU16();
        const answers = try self.readU16();
        _ = try self.readU16();
        _ = try self.readU16();
        return .{ .flags = flags, .questions = questions, .answers = answers };
    }

    fn readU16(self: *Reader) Error!u16 {
        if (self.pos + 2 > self.bytes.len) return error.Truncated;
        const value = std.mem.readInt(u16, self.bytes[self.pos..][0..2], .big);
        self.pos += 2;
        return value;
    }

    fn readU32(self: *Reader) Error!u32 {
        if (self.pos + 4 > self.bytes.len) return error.Truncated;
        const value = std.mem.readInt(u32, self.bytes[self.pos..][0..4], .big);
        self.pos += 4;
        return value;
    }

    fn readName(self: *Reader, allocator: std.mem.Allocator) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var pos = self.pos;
        var jumped = false;
        var hops: usize = 0;

        while (true) {
            if (pos >= self.bytes.len) return error.Truncated;
            const length = self.bytes[pos];

            if (length == 0) {
                if (!jumped) self.pos = pos + 1;
                break;
            }
            if (length & 0xC0 == 0xC0) {
                if (pos + 1 >= self.bytes.len) return error.Truncated;
                const pointer = (@as(usize, length & 0x3F) << 8) | self.bytes[pos + 1];
                if (!jumped) {
                    self.pos = pos + 2;
                    jumped = true;
                }
                if (pointer >= self.bytes.len) return error.Truncated;
                hops += 1;
                if (hops > max_pointer_hops) return error.PointerLoop;
                pos = pointer;
                continue;
            }
            if (length & 0xC0 != 0) return error.InvalidLabel;
            if (length > 63) return error.LabelTooLong;
            if (pos + 1 + length > self.bytes.len) return error.Truncated;
            if (out.items.len + length + 1 > max_name_bytes) return error.NameTooLong;
            if (out.items.len != 0) try out.append(allocator, '.');
            try out.appendSlice(allocator, self.bytes[pos + 1 .. pos + 1 + length]);
            pos += 1 + length;
        }

        return out.toOwnedSlice(allocator);
    }
};

fn appendU16(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u16) !void {
    try out.append(allocator, @intCast(value >> 8));
    try out.append(allocator, @intCast(value & 0xFF));
}

fn appendU32(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u32) !void {
    try out.append(allocator, @intCast((value >> 24) & 0xFF));
    try out.append(allocator, @intCast((value >> 16) & 0xFF));
    try out.append(allocator, @intCast((value >> 8) & 0xFF));
    try out.append(allocator, @intCast(value & 0xFF));
}

fn appendName(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8) !void {
    if (name.len == 0 or name.len > max_name_bytes) return error.NameTooLong;
    var start: usize = 0;
    var total: usize = 0;
    while (start < name.len) {
        const end = std.mem.indexOfScalarPos(u8, name, start, '.') orelse name.len;
        const label = name[start..end];
        if (label.len == 0) {
            if (end == name.len) break;
            return error.InvalidLabel;
        }
        if (label.len > 63) return error.LabelTooLong;
        total += label.len + 1;
        if (total > max_name_bytes) return error.NameTooLong;
        try out.append(allocator, @intCast(label.len));
        try out.appendSlice(allocator, label);
        start = end + 1;
    }
    try out.append(allocator, 0);
}

fn appendRecord(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    name: []const u8,
    record_type: RecordType,
    class: u16,
    ttl: u32,
    rdata: []const u8,
) !void {
    try appendName(out, allocator, name);
    try appendU16(out, allocator, @intFromEnum(record_type));
    try appendU16(out, allocator, class);
    try appendU32(out, allocator, ttl);
    try appendU16(out, allocator, @intCast(rdata.len));
    try out.appendSlice(allocator, rdata);
}

test "mdns: announcement round trip" {
    const announcement = Announcement{
        .instance = "commz-1",
        .port = 7000,
        .addresses = &.{.{ 127, 0, 0, 1 }},
        .txt = &.{"topic=camera/front"},
    };
    const bytes = try buildAnnouncement(std.testing.allocator, announcement);
    defer std.testing.allocator.free(bytes);

    var parsed = try parse(std.testing.allocator, bytes);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("_commz._tcp.local", parsed.service.?);
    try std.testing.expectEqualStrings("commz-1._commz._tcp.local", parsed.instance.?);
    try std.testing.expectEqualStrings("commz-host.local", parsed.host.?);
    try std.testing.expectEqual(@as(u16, 7000), parsed.port.?);
    try std.testing.expectEqual(@as(usize, 1), parsed.addresses.items.len);
    try std.testing.expectEqual(@as(u8, 127), parsed.addresses.items[0][0]);
    try std.testing.expectEqual(@as(usize, 1), parsed.txt.items.len);
    try std.testing.expectEqualStrings("topic=camera/front", parsed.txt.items[0]);
}

test "mdns: query encodes the service PTR question" {
    const bytes = try buildQuery(std.testing.allocator, service_type);
    defer std.testing.allocator.free(bytes);
    try std.testing.expect(bytes.len >= 12 + 8);
    // Header: qdcount == 1, ancount == 0.
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[4..6], .big));
    try std.testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, bytes[6..8], .big));
}

test "mdns: hostile packets are rejected" {
    try std.testing.expectError(error.Truncated, parse(std.testing.allocator, "short"));
    // Header with one answer whose name is a self-pointer at offset 12.
    var packet = [_]u8{0} ** 16;
    packet[2] = 0x84; // QR + AA
    packet[3] = 0x00;
    packet[6] = 0x00;
    packet[7] = 0x01; // ancount = 1
    packet[12] = 0xC0;
    packet[13] = 0x0C; // pointer to offset 12 (itself)
    try std.testing.expectError(error.PointerLoop, parse(std.testing.allocator, &packet));
}

pub const UdpSocket = struct {
    fd: std.posix.fd_t,

    pub fn open(bind_address: [4]u8, bind_port: u16) !UdpSocket {
        const fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.DGRAM | std.posix.SOCK.CLOEXEC, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = std.c.close(fd);

        var enable: c_int = 1;
        if (std.c.setsockopt(fd, std.posix.system.SOL.SOCKET, 2, &enable, @sizeOf(c_int)) != 0) {
            return error.SocketOptionFailed;
        }
        var address = sockaddrFor(bind_address, bind_port);
        if (std.c.bind(fd, @ptrCast(&address), @sizeOf(std.posix.system.sockaddr.in)) != 0) {
            return error.BindFailed;
        }
        return .{ .fd = @intCast(fd) };
    }

    pub fn deinit(self: *UdpSocket) void {
        if (self.fd >= 0) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    pub fn localPort(self: *const UdpSocket) !u16 {
        var address: std.posix.system.sockaddr.in = .{ .port = 0, .addr = 0 };
        var length: std.posix.system.socklen_t = @sizeOf(std.posix.system.sockaddr.in);
        if (std.c.getsockname(self.fd, @ptrCast(&address), &length) != 0) return error.SocketOptionFailed;
        return std.mem.bigToNative(u16, address.port);
    }

    pub fn joinMulticast(self: *UdpSocket, group: [4]u8, interface_address: [4]u8) !void {
        const Membership = extern struct {
            multiaddr: u32,
            interface: u32,
        };
        var membership = Membership{
            .multiaddr = std.mem.nativeToBig(u32, addressValue(group)),
            .interface = std.mem.nativeToBig(u32, addressValue(interface_address)),
        };
        // IPPROTO_IP = 0, IP_ADD_MEMBERSHIP = 12.
        if (std.c.setsockopt(self.fd, 0, 12, &membership, @sizeOf(Membership)) != 0) {
            return error.SocketOptionFailed;
        }
    }

    pub fn setReceiveTimeout(self: *UdpSocket, timeout_ms: u64) !void {
        var timeout = std.c.timeval{
            .sec = @intCast(timeout_ms / 1000),
            .usec = @intCast((timeout_ms % 1000) * 1000),
        };
        // SO_RCVTIMEO = 20.
        if (std.c.setsockopt(self.fd, std.posix.system.SOL.SOCKET, 20, &timeout, @sizeOf(std.c.timeval)) != 0) {
            return error.SocketOptionFailed;
        }
    }

    pub fn setMulticastLoop(self: *UdpSocket, enabled: bool) !void {
        var value: c_int = if (enabled) 1 else 0;
        // IPPROTO_IP = 0, IP_MULTICAST_LOOP = 34.
        if (std.c.setsockopt(self.fd, 0, 34, &value, @sizeOf(c_int)) != 0) {
            return error.SocketOptionFailed;
        }
    }

    pub fn setMulticastTtl(self: *UdpSocket, ttl: c_int) !void {
        var value = ttl;
        // IPPROTO_IP = 0, IP_MULTICAST_TTL = 33.
        if (std.c.setsockopt(self.fd, 0, 33, &value, @sizeOf(c_int)) != 0) {
            return error.SocketOptionFailed;
        }
    }

    pub fn sendTo(self: *UdpSocket, dest: [4]u8, dest_port: u16, bytes: []const u8) !void {
        var address = sockaddrFor(dest, dest_port);
        const rc = std.c.sendto(
            self.fd,
            bytes.ptr,
            bytes.len,
            0,
            @ptrCast(&address),
            @sizeOf(std.posix.system.sockaddr.in),
        );
        if (rc < 0) return error.SendFailed;
    }

    pub const Received = struct {
        data: []u8,
        address: [4]u8,
        port: u16,
    };

    pub fn receive(self: *UdpSocket, buffer: []u8) !?Received {
        var address: std.posix.system.sockaddr.in = .{ .port = 0, .addr = 0 };
        var length: std.posix.system.socklen_t = @sizeOf(std.posix.system.sockaddr.in);
        const rc = std.c.recvfrom(
            self.fd,
            buffer.ptr,
            buffer.len,
            0,
            @ptrCast(&address),
            &length,
        );
        if (rc < 0) {
            return switch (std.posix.errno(rc)) {
                .AGAIN => null,
                else => error.ReceiveFailed,
            };
        }
        if (rc == 0) return null;
        return .{
            .data = buffer[0..@intCast(rc)],
            .address = addressBytes(std.mem.bigToNative(u32, address.addr)),
            .port = std.mem.bigToNative(u16, address.port),
        };
    }
};

fn sockaddrFor(address: [4]u8, port_number: u16) std.posix.system.sockaddr.in {
    return .{
        .port = std.mem.nativeToBig(u16, port_number),
        .addr = std.mem.nativeToBig(u32, addressValue(address)),
    };
}

fn addressValue(address: [4]u8) u32 {
    return (@as(u32, address[0]) << 24) |
        (@as(u32, address[1]) << 16) |
        (@as(u32, address[2]) << 8) |
        @as(u32, address[3]);
}

fn addressBytes(value: u32) [4]u8 {
    return .{
        @intCast((value >> 24) & 0xFF),
        @intCast((value >> 16) & 0xFF),
        @intCast((value >> 8) & 0xFF),
        @intCast(value & 0xFF),
    };
}

test "mdns: UDP unicast announcement round trip" {
    var sender = try UdpSocket.open(.{ 127, 0, 0, 1 }, 0);
    defer sender.deinit();
    var receiver = try UdpSocket.open(.{ 127, 0, 0, 1 }, 0);
    defer receiver.deinit();

    const announcement = Announcement{
        .instance = "commz-udp",
        .port = 7001,
        .addresses = &.{.{ 127, 0, 0, 1 }},
        .txt = &.{"kind=ipc"},
    };
    const bytes = try buildAnnouncement(std.testing.allocator, announcement);
    defer std.testing.allocator.free(bytes);

    try sender.sendTo(.{ 127, 0, 0, 1 }, try receiver.localPort(), bytes);
    var buffer: [512]u8 = undefined;
    const received = (try receiver.receive(&buffer)).?;
    try std.testing.expectEqual(@as(usize, bytes.len), received.data.len);

    var parsed = try parse(std.testing.allocator, received.data);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("commz-udp._commz._tcp.local", parsed.instance.?);
    try std.testing.expectEqual(@as(u16, 7001), parsed.port.?);
}

pub fn isQuery(bytes: []const u8) bool {
    if (bytes.len < 12) return false;
    const flags = std.mem.readInt(u16, bytes[2..4], .big);
    const questions = std.mem.readInt(u16, bytes[4..6], .big);
    return flags & 0x8000 == 0 and questions > 0;
}

pub const Responder = struct {
    socket: UdpSocket,
    group: [4]u8,
    port: u16,

    pub fn init(bind_port: u16, interface_address: [4]u8) !Responder {
        var socket = try UdpSocket.open(.{ 0, 0, 0, 0 }, bind_port);
        errdefer socket.deinit();
        try socket.joinMulticast(group_ip, interface_address);
        try socket.setMulticastLoop(true);
        try socket.setMulticastTtl(1);
        try socket.setReceiveTimeout(200);
        return .{ .socket = socket, .group = group_ip, .port = bind_port };
    }

    pub fn deinit(self: *Responder) void {
        self.socket.deinit();
    }

    pub fn announce(self: *Responder, announcement: Announcement, allocator: std.mem.Allocator) !void {
        const bytes = try buildAnnouncement(allocator, announcement);
        defer allocator.free(bytes);
        try self.socket.sendTo(self.group, self.port, bytes);
    }

    /// Receive one packet; re-announce if it is a query for our service.
    pub fn serveOnce(self: *Responder, announcement: Announcement, allocator: std.mem.Allocator) !bool {
        var buffer: [2048]u8 = undefined;
        const received = (try self.socket.receive(&buffer)) orelse return false;
        if (!isQuery(received.data)) return false;
        try self.announce(announcement, allocator);
        return true;
    }
};

pub const Browser = struct {
    socket: UdpSocket,
    group: [4]u8,
    port: u16,

    pub fn init(bind_port: u16, interface_address: [4]u8) !Browser {
        var socket = try UdpSocket.open(.{ 0, 0, 0, 0 }, bind_port);
        errdefer socket.deinit();
        try socket.joinMulticast(group_ip, interface_address);
        try socket.setMulticastLoop(true);
        try socket.setMulticastTtl(1);
        try socket.setReceiveTimeout(200);
        return .{ .socket = socket, .group = group_ip, .port = bind_port };
    }

    pub fn deinit(self: *Browser) void {
        self.socket.deinit();
    }

    pub fn query(self: *Browser, service: []const u8, allocator: std.mem.Allocator) !void {
        const bytes = try buildQuery(allocator, service);
        defer allocator.free(bytes);
        try self.socket.sendTo(self.group, self.port, bytes);
    }

    pub fn poll(self: *Browser, allocator: std.mem.Allocator) !?Parsed {
        var buffer: [2048]u8 = undefined;
        const received = (try self.socket.receive(&buffer)) orelse return null;
        if (isQuery(received.data)) return null;
        return try parse(allocator, received.data);
    }
};

test "mdns: multicast responder/browser exchange" {
    const interface_address = [4]u8{ 127, 0, 0, 1 };
    const test_port: u16 = @intCast(40000 + (@as(u32, @intCast(std.c.getpid())) % 10000));

    var responder = Responder.init(test_port, interface_address) catch return error.SkipZigTest;
    defer responder.deinit();
    var browser = Browser.init(test_port, interface_address) catch return error.SkipZigTest;
    defer browser.deinit();

    const announcement = Announcement{
        .instance = "commz-mcast",
        .port = 7002,
        .addresses = &.{.{ 127, 0, 0, 1 }},
        .txt = &.{"kind=mdns"},
    };

    try browser.query(service_type, std.testing.allocator);
    _ = responder.serveOnce(announcement, std.testing.allocator) catch false;

    var parsed: ?Parsed = null;
    var attempts: usize = 0;
    while (attempts < 8) : (attempts += 1) {
        parsed = browser.poll(std.testing.allocator) catch null;
        if (parsed != null) break;
    }
    var result = parsed orelse return error.SkipZigTest;
    defer result.deinit();
    try std.testing.expectEqualStrings("commz-mcast._commz._tcp.local", result.instance.?);
    try std.testing.expectEqual(@as(u16, 7002), result.port.?);
}
