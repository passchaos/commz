//! Bounded SSDP (UPnP discovery) codec and UDP helpers.
//!
//! SSDP messages are HTTP-like headers over UDP multicast (239.255.255.250:1900)
//! or unicast. This module implements NOTIFY, M-SEARCH and 200 OK response
//! construction/parsing with strict line/header bounds.

const std = @import("std");
const udp = @import("udp.zig");
const UdpSocket = udp.UdpSocket;

pub const group_ip: [4]u8 = .{ 239, 255, 255, 250 };
pub const port: u16 = 1900;
pub const max_message_bytes: usize = 8192;
pub const max_headers: usize = 32;
pub const max_header_line: usize = 512;

pub const Kind = enum {
    notify,
    search,
    response,
    unknown,
};

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const Parsed = struct {
    kind: Kind,
    headers: [max_headers]Header = undefined,
    count: usize = 0,

    pub fn header(self: *const Parsed, name: []const u8) ?[]const u8 {
        for (self.headers[0..self.count]) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, name)) return entry.value;
        }
        return null;
    }
};

pub const Error = error{
    TooLarge,
    TooManyHeaders,
    InvalidStartLine,
    InvalidHeader,
    MissingHeader,
    OutOfMemory,
};

pub const Notify = struct {
    usn: []const u8,
    nt: []const u8 = "upnp:rootdevice",
    nts: []const u8 = "ssdp:alive",
    location: []const u8,
    server: []const u8 = "commz/0.1 UPnP/1.1",
    cache_control: []const u8 = "max-age=120",
};

pub const Search = struct {
    st: []const u8 = "ssdp:all",
    mx: u32 = 1,
    man: []const u8 = "\"ssdp:discover\"",
};

pub const Response = struct {
    st: []const u8,
    usn: []const u8,
    location: []const u8,
    server: []const u8 = "commz/0.1 UPnP/1.1",
    cache_control: []const u8 = "max-age=120",
};

pub fn buildNotify(allocator: std.mem.Allocator, notify: Notify) ![]u8 {
    if (notify.location.len == 0) return error.MissingHeader;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "NOTIFY * HTTP/1.1\r\n");
    try appendHeader(&out, allocator, "HOST", "239.255.255.250:1900");
    try appendHeader(&out, allocator, "NT", notify.nt);
    try appendHeader(&out, allocator, "NTS", notify.nts);
    try appendHeader(&out, allocator, "USN", notify.usn);
    try appendHeader(&out, allocator, "LOCATION", notify.location);
    try appendHeader(&out, allocator, "SERVER", notify.server);
    try appendHeader(&out, allocator, "CACHE-CONTROL", notify.cache_control);
    try out.appendSlice(allocator, "\r\n");
    return out.toOwnedSlice(allocator);
}

pub fn buildSearch(allocator: std.mem.Allocator, search: Search) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "M-SEARCH * HTTP/1.1\r\n");
    try appendHeader(&out, allocator, "HOST", "239.255.255.250:1900");
    try appendHeader(&out, allocator, "MAN", search.man);
    var mx_buffer: [16]u8 = undefined;
    const mx_text = try std.fmt.bufPrint(&mx_buffer, "{d}", .{search.mx});
    try appendHeader(&out, allocator, "MX", mx_text);
    try appendHeader(&out, allocator, "ST", search.st);
    try out.appendSlice(allocator, "\r\n");
    return out.toOwnedSlice(allocator);
}

pub fn buildResponse(allocator: std.mem.Allocator, response: Response) ![]u8 {
    if (response.st.len == 0 or response.usn.len == 0 or response.location.len == 0) return error.MissingHeader;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "HTTP/1.1 200 OK\r\n");
    try appendHeader(&out, allocator, "ST", response.st);
    try appendHeader(&out, allocator, "USN", response.usn);
    try appendHeader(&out, allocator, "LOCATION", response.location);
    try appendHeader(&out, allocator, "SERVER", response.server);
    try appendHeader(&out, allocator, "CACHE-CONTROL", response.cache_control);
    try out.appendSlice(allocator, "\r\n");
    return out.toOwnedSlice(allocator);
}

pub fn parse(bytes: []const u8) !Parsed {
    if (bytes.len > max_message_bytes) return error.TooLarge;
    var lines = std.mem.splitSequence(u8, bytes, "\r\n");
    const start = lines.next() orelse return error.InvalidStartLine;
    const kind: Kind = if (std.mem.startsWith(u8, start, "NOTIFY "))
        .notify
    else if (std.mem.startsWith(u8, start, "M-SEARCH "))
        .search
    else if (std.mem.startsWith(u8, start, "HTTP/1.1 200"))
        .response
    else
        return error.InvalidStartLine;

    var parsed = Parsed{ .kind = kind };
    while (lines.next()) |line| {
        if (line.len == 0) break;
        if (line.len > max_header_line) return error.InvalidHeader;
        if (parsed.count >= max_headers) return error.TooManyHeaders;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeader;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (name.len == 0 or value.len == 0) return error.InvalidHeader;
        parsed.headers[parsed.count] = .{ .name = name, .value = value };
        parsed.count += 1;
    }

    switch (kind) {
        .notify => {
            if (parsed.header("NT") == null or parsed.header("NTS") == null or
                parsed.header("USN") == null or parsed.header("LOCATION") == null)
            {
                return error.MissingHeader;
            }
        },
        .search => {
            if (parsed.header("MAN") == null or parsed.header("MX") == null or
                parsed.header("ST") == null)
            {
                return error.MissingHeader;
            }
        },
        .response => {
            if (parsed.header("ST") == null or parsed.header("USN") == null or
                parsed.header("LOCATION") == null)
            {
                return error.MissingHeader;
            }
        },
        .unknown => unreachable,
    }
    return parsed;
}

fn appendHeader(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8, value: []const u8) !void {
    try out.appendSlice(allocator, name);
    try out.appendSlice(allocator, ": ");
    try out.appendSlice(allocator, value);
    try out.appendSlice(allocator, "\r\n");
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
        try socket.setReceiveTimeout(200);
        return .{ .socket = socket, .group = group_ip, .port = bind_port };
    }

    pub fn deinit(self: *Responder) void {
        self.socket.deinit();
    }

    /// Receive one M-SEARCH and send a unicast response to its sender.
    pub fn serveOnce(self: *Responder, response: Response, allocator: std.mem.Allocator) !bool {
        var buffer: [2048]u8 = undefined;
        const received = (try self.socket.receive(&buffer)) orelse return false;
        const message = parse(received.data) catch return false;
        if (message.kind != .search) return false;
        const bytes = try buildResponse(allocator, response);
        defer allocator.free(bytes);
        try self.socket.sendTo(received.address, received.port, bytes);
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
        try socket.setReceiveTimeout(200);
        return .{ .socket = socket, .group = group_ip, .port = bind_port };
    }

    pub fn deinit(self: *Browser) void {
        self.socket.deinit();
    }

    pub fn search(self: *Browser, search_message: Search, allocator: std.mem.Allocator) !void {
        const bytes = try buildSearch(allocator, search_message);
        defer allocator.free(bytes);
        try self.socket.sendTo(self.group, self.port, bytes);
    }

    pub fn poll(self: *Browser) !?Parsed {
        var buffer: [2048]u8 = undefined;
        const received = (try self.socket.receive(&buffer)) orelse return null;
        return parse(received.data) catch null;
    }
};

test "ssdp: notify/search/response round trip" {
    const notify_bytes = try buildNotify(std.testing.allocator, .{
        .usn = "uuid:commz-1",
        .location = "http://127.0.0.1:8080/desc.xml",
    });
    defer std.testing.allocator.free(notify_bytes);
    const notify = try parse(notify_bytes);
    try std.testing.expectEqual(Kind.notify, notify.kind);
    try std.testing.expectEqualStrings("uuid:commz-1", notify.header("USN").?);
    try std.testing.expectEqualStrings("upnp:rootdevice", notify.header("NT").?);

    const search_bytes = try buildSearch(std.testing.allocator, .{});
    defer std.testing.allocator.free(search_bytes);
    const search = try parse(search_bytes);
    try std.testing.expectEqual(Kind.search, search.kind);
    try std.testing.expectEqualStrings("ssdp:all", search.header("ST").?);

    const response_bytes = try buildResponse(std.testing.allocator, .{
        .st = "upnp:rootdevice",
        .usn = "uuid:commz-1",
        .location = "http://127.0.0.1:8080/desc.xml",
    });
    defer std.testing.allocator.free(response_bytes);
    const response = try parse(response_bytes);
    try std.testing.expectEqual(Kind.response, response.kind);
    try std.testing.expectEqualStrings("http://127.0.0.1:8080/desc.xml", response.header("LOCATION").?);
}

test "ssdp: hostile messages are rejected" {
    try std.testing.expectError(error.InvalidStartLine, parse("GET / HTTP/1.1\r\n\r\n"));
    try std.testing.expectError(error.InvalidHeader, parse("M-SEARCH * HTTP/1.1\r\nbad\r\n\r\n"));
    try std.testing.expectError(error.MissingHeader, parse("M-SEARCH * HTTP/1.1\r\nHOST: x\r\n\r\n"));
    var oversized = [_]u8{'x'} ** (max_message_bytes + 1);
    try std.testing.expectError(error.TooLarge, parse(&oversized));
}

test "ssdp: unicast search/response exchange" {
    var responder_socket = try UdpSocket.open(.{ 127, 0, 0, 1 }, 0);
    defer responder_socket.deinit();
    var browser_socket = try UdpSocket.open(.{ 127, 0, 0, 1 }, 0);
    defer browser_socket.deinit();

    const search_bytes = try buildSearch(std.testing.allocator, .{});
    defer std.testing.allocator.free(search_bytes);
    try browser_socket.sendTo(.{ 127, 0, 0, 1 }, try responder_socket.localPort(), search_bytes);

    var buffer: [2048]u8 = undefined;
    const request = (try responder_socket.receive(&buffer)).?;
    const parsed_request = try parse(request.data);
    try std.testing.expectEqual(Kind.search, parsed_request.kind);

    const response_bytes = try buildResponse(std.testing.allocator, .{
        .st = "upnp:rootdevice",
        .usn = "uuid:commz-1",
        .location = "http://127.0.0.1:8080/desc.xml",
    });
    defer std.testing.allocator.free(response_bytes);
    try responder_socket.sendTo(request.address, request.port, response_bytes);

    var response_buffer: [2048]u8 = undefined;
    const response = (try browser_socket.receive(&response_buffer)).?;
    const parsed_response = try parse(response.data);
    try std.testing.expectEqual(Kind.response, parsed_response.kind);
    try std.testing.expectEqualStrings("uuid:commz-1", parsed_response.header("USN").?);
}
