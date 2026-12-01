//! FastDDS-compatible XML QoS profiles.
//!
//! The supported document shape is the practical subset used by FastDDS and
//! ROS 2:
//!
//!   <dds>
//!     <transport_descriptors>
//!       <transport_descriptor>
//!         <transport_id>udp4</transport_id><type>UDPv4</type>
//!         <interfaceWhiteList><address>...</address></interfaceWhiteList>
//!       </transport_descriptor>
//!     </transport_descriptors>
//!     <profiles>
//!       <data_writer profile_name="w" is_default_profile="true">
//!         <qos> ... </qos>
//!       </data_writer>
//!       <data_reader profile_name="r"><qos> ... </qos></data_reader>
//!       <publisher profile_name="p"><qos> ... </qos><topic>...</topic></publisher>
//!       <subscriber profile_name="s"><qos> ... </qos></subscriber>
//!       <participant profile_name="part"><domainId>...</domainId><rtps>...</rtps></participant>
//!     </profiles>
//!   </dds>
//!
//! Element and value spellings follow FastDDS 2.6 (`latencyBudget`,
//! `userData`, `<kind>RELIABLE</kind>`, `<kind>KEEP_LAST</kind>`, hexadecimal
//! dotted octet vectors, `<sec>`/`<nanosec>` durations). snake_case aliases
//! are accepted as well. Unknown policies are ignored so profiles written for
//! FastDDS features ddsz does not implement still load.
//!
//! QoS structs, participant profiles and transport descriptors borrow their
//! byte slices from the `Profiles` arena; keep the `Profiles` value alive
//! while the returned values are in use.

const std = @import("std");
const types = @import("../rtps/types.zig");
const qos = @import("qos.zig");
const topic_mod = @import("topic.zig");
const transport = @import("../transport/socket.zig");

pub const Error = error{ InvalidProfile, OutOfMemory };

/// FastDDS transport descriptor kind (`<transport_descriptor><type>`).
pub const TransportKind = enum { udp_v4, udp_v6, tcp_v4, tcp_v6, shm, unknown };

/// FastDDS `<tls>` block. Paths are taken verbatim from the profile; the
/// caller loads and converts them because `Config.tcp_tls` takes DER slices.
pub const TlsFiles = struct {
    cert_chain_file: []const u8 = "",
    private_key_file: []const u8 = "",
    verify_file: []const u8 = "",
    password: []const u8 = "",
};

/// One `<transport_descriptor>` entry.
pub const TransportDescriptor = struct {
    id: []const u8,
    kind: TransportKind = .unknown,
    /// `<interfaceWhiteList>` entries, split by family.
    interfaces_v4: []const [4]u8 = &.{},
    interfaces_v6: []const [16]u8 = &.{},
    send_buffer_bytes: ?u32 = null,
    receive_buffer_bytes: ?u32 = null,
    max_message_size: ?u32 = null,
    ttl: ?u8 = null,
    non_blocking_send: ?bool = null,
    /// `<listening_ports>` for TCP descriptors.
    listening_ports: []const u16 = &.{},
    tls: ?TlsFiles = null,
};

pub const DiscoveryProtocol = enum { none, simple, client, server, backup, super_client };

/// One FastDDS `<participant profile_name="...">` entry. All slices borrow
/// the `Profiles` arena.
pub const ParticipantProfile = struct {
    name: []const u8,
    domain_id: ?u32 = null,
    guid_prefix: ?[12]u8 = null,
    participant_id: ?u16 = null,
    rtps_name: []const u8 = "",
    use_builtin_transports: ?bool = null,
    builtin_transports: ?[]const u8 = null,
    user_transports: []const []const u8 = &.{},
    send_buffer_bytes: ?u32 = null,
    receive_buffer_bytes: ?u32 = null,
    lease_duration_ms: ?u64 = null,
    announce_interval_ms: ?u64 = null,
    discovery_protocol: ?DiscoveryProtocol = null,
    /// `<builtin><initialPeersList>` as UDP/TCP addresses.
    initial_peers: []const transport.Address = &.{},
    /// `<builtin><metatrafficUnicastLocatorList>`.
    metatraffic_unicast: []const transport.Address = &.{},
    /// One address per `<discoveryServersList><RemoteServer>`; the first
    /// locator of each server is used.
    discovery_servers: []const transport.Address = &.{},
    /// Parallel to `discovery_servers`; all-zero when the profile omits
    /// `prefix`, so callers can fall back to the FastDDS position schema.
    discovery_server_prefixes: []const types.GuidPrefix = &.{},
    /// `<builtin><avoid_builtin_multicast>`.
    avoid_builtin_multicast: ?bool = null,
};

const Element = struct {
    /// Start of the opening tag (`<`).
    open_start: usize,
    /// First byte after the opening tag.
    body_start: usize,
    /// Start of the closing tag.
    body_end: usize,
    /// First byte after the closing tag.
    end: usize,
};

fn findElement(input: []const u8, tag: []const u8, from: usize) ?Element {
    var pos = from;
    while (std.mem.indexOfPos(u8, input, pos, "<")) |lt| {
        const after = lt + 1;
        if (after >= input.len) return null;
        if (input[after] == '/' or input[after] == '!' or input[after] == '?') {
            pos = after;
            continue;
        }
        if (!std.mem.startsWith(u8, input[after..], tag)) {
            pos = after;
            continue;
        }
        const name_end = after + tag.len;
        if (name_end >= input.len) return null;
        const next = input[name_end];
        if (next != '>' and next != '/' and !std.ascii.isWhitespace(next)) {
            pos = name_end;
            continue;
        }
        const open_end = std.mem.indexOfScalarPos(u8, input, name_end, '>') orelse return null;
        if (input[open_end - 1] == '/') {
            return .{ .open_start = lt, .body_start = open_end + 1, .body_end = open_end + 1, .end = open_end + 1 };
        }
        var close_buf: [64]u8 = undefined;
        const close = std.fmt.bufPrint(&close_buf, "</{s}>", .{tag}) catch return null;
        const body_end = std.mem.indexOfPos(u8, input, open_end + 1, close) orelse return null;
        return .{
            .open_start = lt,
            .body_start = open_end + 1,
            .body_end = body_end,
            .end = body_end + close.len,
        };
    }
    return null;
}

fn childBody(input: []const u8, tag: []const u8) ?[]const u8 {
    const element = findElement(input, tag, 0) orelse return null;
    return input[element.body_start..element.body_end];
}

fn childBodyAny(input: []const u8, tags: []const []const u8) ?[]const u8 {
    for (tags) |tag| {
        if (childBody(input, tag)) |body| return body;
    }
    return null;
}

fn childText(input: []const u8, tag: []const u8) ?[]const u8 {
    const body = childBody(input, tag) orelse return null;
    if (std.mem.indexOfScalar(u8, body, '<') != null) return null;
    return std.mem.trim(u8, body, " \t\r\n");
}

fn attribute(open_tag: []const u8, name: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, open_tag, pos, name)) |found| {
        const before_ok = found == 0 or !isNameChar(open_tag[found - 1]);
        var cursor = found + name.len;
        if (!before_ok) {
            pos = cursor;
            continue;
        }
        while (cursor < open_tag.len and std.ascii.isWhitespace(open_tag[cursor])) cursor += 1;
        if (cursor >= open_tag.len or open_tag[cursor] != '=') {
            pos = cursor;
            continue;
        }
        cursor += 1;
        while (cursor < open_tag.len and std.ascii.isWhitespace(open_tag[cursor])) cursor += 1;
        if (cursor >= open_tag.len) return null;
        const quote = open_tag[cursor];
        if (quote != '"' and quote != '\'') return null;
        cursor += 1;
        const end = std.mem.indexOfScalarPos(u8, open_tag, cursor, quote) orelse return null;
        return open_tag[cursor..end];
    }
    return null;
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn parseBool(text: []const u8) ?bool {
    const value = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(value, "true") or std.mem.eql(u8, value, "1")) return true;
    if (std.ascii.eqlIgnoreCase(value, "false") or std.mem.eql(u8, value, "0")) return false;
    return null;
}

fn parseI32(text: []const u8) ?i32 {
    return std.fmt.parseInt(i32, std.mem.trim(u8, text, " \t\r\n"), 10) catch null;
}

fn parseU32(text: []const u8) ?u32 {
    return std.fmt.parseInt(u32, std.mem.trim(u8, text, " \t\r\n"), 10) catch null;
}

/// Parse a `<sec>`/`<nanosec>` duration, or an infinity keyword.
fn parseDuration(block: []const u8) ?types.Duration {
    const text = std.mem.trim(u8, block, " \t\r\n");
    if (containsIgnoreCase(text, "INFINITY") or containsIgnoreCase(text, "INFINITE")) {
        return types.Duration.infinite;
    }
    const sec_text = childText(block, "sec");
    const nsec_text = childText(block, "nanosec");
    if (sec_text == null and nsec_text == null) return null;
    const seconds = if (sec_text) |value| std.fmt.parseInt(i64, value, 10) catch 0 else 0;
    const nanos = if (nsec_text) |value| std.fmt.parseInt(i64, value, 10) catch 0 else 0;
    if (seconds < 0 or nanos < 0) return null;
    return types.Duration.fromNanos(seconds * std.time.ns_per_s + nanos);
}

/// FastDDS encodes octet vectors as hexadecimal bytes separated by dots
/// (`01.02.03`). Whitespace-separated tokens are accepted too.
fn parseOctets(alloc: std.mem.Allocator, block: []const u8) Error!?[]const u8 {
    const value = childText(block, "value") orelse return null;
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var tokens = std.mem.tokenizeAny(u8, value, ". \t\r\n");
    while (tokens.next()) |token| {
        const byte = std.fmt.parseInt(u8, token, 16) catch return error.InvalidProfile;
        try list.append(alloc, byte);
    }
    return try list.toOwnedSlice(alloc);
}

fn parsePartition(alloc: std.mem.Allocator, block: []const u8) Error!?[]const u8 {
    const names = childBody(block, "names") orelse return null;
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(alloc);
    var pos: usize = 0;
    var first = true;
    while (findElement(names, "name", pos)) |element| {
        const name = std.mem.trim(u8, names[element.body_start..element.body_end], " \t\r\n");
        if (!first) try list.append(alloc, ',');
        first = false;
        try list.appendSlice(alloc, name);
        pos = element.end;
    }
    return try list.toOwnedSlice(alloc);
}

const ParsedIp = union(enum) { v4: [4]u8, v6: [16]u8 };

fn parseIpLiteral(text: []const u8) ?ParsedIp {
    const value = std.mem.trim(u8, text, " \t\r\n");
    if (std.Io.net.IpAddress.parseIp4(value, 0)) |address| {
        return .{ .v4 = address.ip4.bytes };
    } else |_| {}
    if (std.Io.net.IpAddress.parseIp6(value, 0)) |address| {
        return .{ .v6 = address.ip6.bytes };
    } else |_| {}
    return null;
}

/// FastDDS writes GUID prefixes as twelve dot-separated hex bytes
/// (`44.53.00.5f.45.50.52.4f.53.49.4d.41`).
fn parseGuid(text: []const u8) ?[12]u8 {
    const value = std.mem.trim(u8, text, " \t\r\n");
    var out: [12]u8 = undefined;
    var tokens = std.mem.splitScalar(u8, value, '.');
    var index: usize = 0;
    while (tokens.next()) |token| {
        if (index == out.len) return null;
        out[index] = std.fmt.parseInt(u8, std.mem.trim(u8, token, " \t\r\n"), 16) catch return null;
        index += 1;
    }
    if (index != out.len) return null;
    return out;
}

fn parseTransportKind(text: []const u8) TransportKind {
    const value = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(value, "UDPv4")) return .udp_v4;
    if (std.ascii.eqlIgnoreCase(value, "UDPv6")) return .udp_v6;
    if (std.ascii.eqlIgnoreCase(value, "TCPv4")) return .tcp_v4;
    if (std.ascii.eqlIgnoreCase(value, "TCPv6")) return .tcp_v6;
    if (std.ascii.eqlIgnoreCase(value, "SHM")) return .shm;
    return .unknown;
}

fn parseDiscoveryProtocol(text: []const u8) ?DiscoveryProtocol {
    const value = std.mem.trim(u8, text, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(value, "NONE")) return .none;
    if (std.ascii.eqlIgnoreCase(value, "SIMPLE")) return .simple;
    if (std.ascii.eqlIgnoreCase(value, "CLIENT")) return .client;
    if (std.ascii.eqlIgnoreCase(value, "SERVER")) return .server;
    if (std.ascii.eqlIgnoreCase(value, "BACKUP")) return .backup;
    if (std.ascii.eqlIgnoreCase(value, "SUPER_CLIENT")) return .super_client;
    return null;
}

fn parseDurationMillis(block: []const u8) ?u64 {
    const duration = parseDuration(block) orelse return null;
    if (duration.isInfinite()) return null;
    const nanos = duration.toNanos();
    if (nanos < 0) return null;
    return @intCast(@divTrunc(nanos, std.time.ns_per_ms));
}

const AddressLists = struct {
    v4: []const [4]u8 = &.{},
    v6: []const [16]u8 = &.{},
};

fn parseAddressList(alloc: std.mem.Allocator, block: []const u8) Error!AddressLists {
    var v4: std.ArrayListUnmanaged([4]u8) = .empty;
    var v6: std.ArrayListUnmanaged([16]u8) = .empty;
    var pos: usize = 0;
    while (findElement(block, "address", pos)) |element| {
        pos = element.end;
        const text = block[element.body_start..element.body_end];
        const parsed = parseIpLiteral(text) orelse continue;
        switch (parsed) {
            .v4 => |bytes| try v4.append(alloc, bytes),
            .v6 => |bytes| try v6.append(alloc, bytes),
        }
    }
    return .{
        .v4 = try v4.toOwnedSlice(alloc),
        .v6 = try v6.toOwnedSlice(alloc),
    };
}

fn parsePortList(alloc: std.mem.Allocator, block: []const u8) Error![]const u16 {
    var ports: std.ArrayListUnmanaged(u16) = .empty;
    var pos: usize = 0;
    while (findElement(block, "port", pos)) |element| {
        pos = element.end;
        const text = std.mem.trim(u8, block[element.body_start..element.body_end], " \t\r\n");
        const port = std.fmt.parseInt(u16, text, 10) catch continue;
        try ports.append(alloc, port);
    }
    return try ports.toOwnedSlice(alloc);
}

fn parseIdList(alloc: std.mem.Allocator, parent: []const u8, tag: []const u8) Error![]const []const u8 {
    const list = childBody(parent, tag) orelse return &.{};
    var ids: std.ArrayListUnmanaged([]const u8) = .empty;
    // The XSD spells the entries `<id>`, but FastDDS 2.6's parser looks for
    // `<transport_id>` inside `<userTransports>`. Accept both.
    try appendIdElements(alloc, list, "id", &ids);
    try appendIdElements(alloc, list, "transport_id", &ids);
    return try ids.toOwnedSlice(alloc);
}

fn appendIdElements(
    alloc: std.mem.Allocator,
    list: []const u8,
    tag: []const u8,
    ids: *std.ArrayListUnmanaged([]const u8),
) Error!void {
    var pos: usize = 0;
    while (findElement(list, tag, pos)) |element| {
        pos = element.end;
        const text = std.mem.trim(u8, list[element.body_start..element.body_end], " \t\r\n");
        try ids.append(alloc, try alloc.dupe(u8, text));
    }
}

fn parseTlsFiles(alloc: std.mem.Allocator, block: []const u8) Error!TlsFiles {
    var files = TlsFiles{};
    if (childText(block, "cert_chain_file")) |text| files.cert_chain_file = try alloc.dupe(u8, text);
    if (childText(block, "private_key_file")) |text| files.private_key_file = try alloc.dupe(u8, text);
    if (childText(block, "verify_file")) |text| files.verify_file = try alloc.dupe(u8, text);
    if (childText(block, "password")) |text| files.password = try alloc.dupe(u8, text);
    return files;
}

fn parseLocatorAddress(body: []const u8, kind: transport.Address.Kind, family: transport.Address.Family) ?transport.Address {
    const address_text = childText(body, "address") orelse return null;
    const parsed = parseIpLiteral(address_text) orelse return null;
    var address = transport.Address{ .kind = kind, .family = family };
    switch (family) {
        .v4 => switch (parsed) {
            .v4 => |bytes| address.ip = bytes,
            .v6 => return null,
        },
        .v6 => switch (parsed) {
            .v6 => |bytes| address.ip6 = bytes,
            .v4 => return null,
        },
    }
    const port_text = childText(body, "port");
    const physical_text = childText(body, "physical_port");
    if (physical_text) |text| {
        // FastDDS TCP locators carry the physical port separately from the
        // logical port; ddsz's Address mirrors that split.
        address.port = std.fmt.parseInt(u16, text, 10) catch 0;
        address.logical_port = if (port_text) |port| std.fmt.parseInt(u16, port, 10) catch 0 else 0;
    } else if (port_text) |text| {
        address.port = std.fmt.parseInt(u16, text, 10) catch 0;
    }
    return address;
}

fn parseLocatorList(alloc: std.mem.Allocator, parent: []const u8, tag: []const u8) Error![]const transport.Address {
    const list = childBody(parent, tag) orelse return &.{};
    var addresses: std.ArrayListUnmanaged(transport.Address) = .empty;
    var pos: usize = 0;
    while (findElement(list, "locator", pos)) |element| {
        pos = element.end;
        const body = list[element.body_start..element.body_end];
        if (childBody(body, "udpv4")) |locator| {
            if (parseLocatorAddress(locator, .udp, .v4)) |address| try addresses.append(alloc, address);
        } else if (childBody(body, "udpv6")) |locator| {
            if (parseLocatorAddress(locator, .udp, .v6)) |address| try addresses.append(alloc, address);
        } else if (childBody(body, "tcpv4")) |locator| {
            if (parseLocatorAddress(locator, .tcp, .v4)) |address| try addresses.append(alloc, address);
        } else if (childBody(body, "tcpv6")) |locator| {
            if (parseLocatorAddress(locator, .tcp, .v6)) |address| try addresses.append(alloc, address);
        }
    }
    return try addresses.toOwnedSlice(alloc);
}

fn parseParticipantProfile(alloc: std.mem.Allocator, body: []const u8) Error!ParticipantProfile {
    var profile = ParticipantProfile{ .name = "" };
    if (childText(body, "domainId")) |text| profile.domain_id = parseU32(text);
    const rtps = childBody(body, "rtps") orelse return profile;
    if (childText(rtps, "name")) |text| profile.rtps_name = try alloc.dupe(u8, text);
    if (childText(rtps, "prefix")) |text| profile.guid_prefix = parseGuid(text);
    if (childText(rtps, "participantID")) |text| {
        const value = parseI32(text) orelse 0;
        if (value >= 0 and value <= std.math.maxInt(u16)) profile.participant_id = @intCast(value);
    }
    if (childText(rtps, "sendSocketBufferSize")) |text| profile.send_buffer_bytes = parseU32(text);
    if (childText(rtps, "listenSocketBufferSize")) |text| profile.receive_buffer_bytes = parseU32(text);
    if (childText(rtps, "useBuiltinTransports")) |text| profile.use_builtin_transports = parseBool(text);
    if (childText(rtps, "builtinTransports")) |text| profile.builtin_transports = try alloc.dupe(u8, text);
    profile.user_transports = try parseIdList(alloc, rtps, "userTransports");
    if (childBody(rtps, "builtin")) |builtin| {
        if (childBody(builtin, "discovery_config")) |discovery| {
            if (childText(discovery, "discoveryProtocol")) |text| profile.discovery_protocol = parseDiscoveryProtocol(text);
            if (childBody(discovery, "leaseDuration")) |block| profile.lease_duration_ms = parseDurationMillis(block);
            if (childBody(discovery, "leaseAnnouncement")) |block| profile.announce_interval_ms = parseDurationMillis(block);
            if (childBody(discovery, "discoveryServersList")) |servers| {
                var addresses: std.ArrayListUnmanaged(transport.Address) = .empty;
                var prefixes: std.ArrayListUnmanaged(types.GuidPrefix) = .empty;
                var pos: usize = 0;
                while (findElement(servers, "RemoteServer", pos)) |server| {
                    pos = server.end;
                    const open_tag = servers[server.open_start..server.body_start];
                    const prefix = if (attribute(open_tag, "prefix")) |text| parseGuid(text) else null;
                    const server_body = servers[server.body_start..server.body_end];
                    const locators = try parseLocatorList(alloc, server_body, "metatrafficUnicastLocatorList");
                    if (locators.len == 0) continue;
                    try addresses.append(alloc, locators[0]);
                    try prefixes.append(alloc, .{ .bytes = prefix orelse [_]u8{0} ** 12 });
                }
                profile.discovery_servers = try addresses.toOwnedSlice(alloc);
                profile.discovery_server_prefixes = try prefixes.toOwnedSlice(alloc);
            }
        }
        profile.initial_peers = try parseLocatorList(alloc, builtin, "initialPeersList");
        profile.metatraffic_unicast = try parseLocatorList(alloc, builtin, "metatrafficUnicastLocatorList");
        if (childText(builtin, "avoid_builtin_multicast")) |text| profile.avoid_builtin_multicast = parseBool(text);
    }
    return profile;
}

fn applyReliability(comptime Q: type, q: *Q, block: []const u8) void {
    if (childText(block, "kind")) |kind| {
        if (containsIgnoreCase(kind, "BEST_EFFORT")) {
            q.reliability.kind = .best_effort;
        } else if (containsIgnoreCase(kind, "RELIABLE")) {
            q.reliability.kind = .reliable;
        }
    }
    if (childBodyAny(block, &.{ "max_blocking_time", "maxBlockingTime" })) |body| {
        if (parseDuration(body)) |duration| q.reliability.max_blocking_time = duration;
    }
}

fn applyPublishMode(comptime Q: type, q: *Q, block: []const u8) void {
    const kind = childText(block, "kind") orelse return;
    // Check ASYNCHRONOUS first: its name contains SYNCHRONOUS.
    if (containsIgnoreCase(kind, "ASYNCHRONOUS")) {
        q.publish_mode = .asynchronous;
    } else if (containsIgnoreCase(kind, "SYNCHRONOUS")) {
        q.publish_mode = .synchronous;
    }
}

fn applyDurability(comptime Q: type, q: *Q, block: []const u8) void {
    const kind = childText(block, "kind") orelse return;
    if (containsIgnoreCase(kind, "TRANSIENT_LOCAL")) {
        q.durability.kind = .transient_local;
    } else if (containsIgnoreCase(kind, "TRANSIENT")) {
        q.durability.kind = .transient;
    } else if (containsIgnoreCase(kind, "PERSISTENT")) {
        q.durability.kind = .persistent;
    } else if (containsIgnoreCase(kind, "VOLATILE")) {
        q.durability.kind = .volatile_;
    }
}

fn applyHistory(comptime H: type, history: *H, block: []const u8) void {
    if (childText(block, "kind")) |kind| {
        if (containsIgnoreCase(kind, "KEEP_ALL")) {
            history.kind = .keep_all;
        } else if (containsIgnoreCase(kind, "KEEP_LAST")) {
            history.kind = .keep_last;
        }
    }
    if (childText(block, "depth")) |depth| {
        if (parseI32(depth)) |value| history.depth = value;
    }
}

fn applyResourceLimits(comptime R: type, limits: *R, block: []const u8) void {
    if (childText(block, "max_samples")) |text| {
        if (parseU32(text)) |value| limits.max_samples = value;
    }
    if (childText(block, "max_instances")) |text| {
        if (parseU32(text)) |value| limits.max_instances = value;
    }
    if (childText(block, "max_samples_per_instance")) |text| {
        if (parseU32(text)) |value| limits.max_samples_per_instance = value;
    }
}

fn applyLiveliness(comptime Q: type, q: *Q, block: []const u8) void {
    if (childText(block, "kind")) |kind| {
        if (containsIgnoreCase(kind, "MANUAL_BY_PARTICIPANT")) {
            q.liveliness.kind = .manual_by_participant;
        } else if (containsIgnoreCase(kind, "MANUAL_BY_TOPIC")) {
            q.liveliness.kind = .manual_by_topic;
        } else if (containsIgnoreCase(kind, "AUTOMATIC")) {
            q.liveliness.kind = .automatic;
        }
    }
    if (childBodyAny(block, &.{ "lease_duration", "leaseDuration" })) |body| {
        if (parseDuration(body)) |duration| q.liveliness.lease_duration = duration;
    }
}

fn applyPresentation(comptime Q: type, q: *Q, block: []const u8) void {
    if (childBodyAny(block, &.{ "access_scope", "accessScope" })) |scope_body| {
        const scope = std.mem.trim(u8, scope_body, " \t\r\n");
        if (containsIgnoreCase(scope, "GROUP")) {
            q.presentation.access_scope = .group;
        } else if (containsIgnoreCase(scope, "TOPIC")) {
            q.presentation.access_scope = .topic;
        } else if (containsIgnoreCase(scope, "INSTANCE")) {
            q.presentation.access_scope = .instance;
        }
    } else if (childText(block, "access_scope")) |scope| {
        if (containsIgnoreCase(scope, "GROUP")) {
            q.presentation.access_scope = .group;
        } else if (containsIgnoreCase(scope, "TOPIC")) {
            q.presentation.access_scope = .topic;
        }
    }
    if (childText(block, "coherent_access")) |text| {
        if (parseBool(text)) |value| q.presentation.coherent_access = value;
    }
    if (childText(block, "ordered_access")) |text| {
        if (parseBool(text)) |value| q.presentation.ordered_access = value;
    }
}

fn applyTypeConsistency(consistency: *qos.TypeConsistency, block: []const u8) void {
    if (childText(block, "kind")) |kind| {
        if (containsIgnoreCase(kind, "DISALLOW")) {
            consistency.kind = .disallow_type_coercion;
        } else if (containsIgnoreCase(kind, "ALLOW")) {
            consistency.kind = .allow_type_coercion;
        }
    }
    if (childText(block, "ignore_sequence_bounds")) |text| {
        if (parseBool(text)) |value| consistency.ignore_sequence_bounds = value;
    }
    if (childText(block, "ignore_string_bounds")) |text| {
        if (parseBool(text)) |value| consistency.ignore_string_bounds = value;
    }
    if (childText(block, "ignore_member_names")) |text| {
        if (parseBool(text)) |value| consistency.ignore_member_names = value;
    }
    if (childText(block, "prevent_type_widening")) |text| {
        if (parseBool(text)) |value| consistency.prevent_type_widening = value;
    }
    if (childText(block, "force_type_validation")) |text| {
        if (parseBool(text)) |value| consistency.force_type_validation = value;
    }
}

/// Apply the policies shared by writer and reader QoS. Fields that only one
/// side has are guarded with `@hasField`.
fn applyCommonPolicies(alloc: std.mem.Allocator, q: anytype, block: []const u8) Error!void {
    const Q = @TypeOf(q.*);
    if (childBodyAny(block, &.{ "reliability", "reliabilityQos" })) |body| applyReliability(Q, q, body);
    if (comptime @hasField(Q, "publish_mode")) {
        if (childBodyAny(block, &.{ "publishMode", "publish_mode" })) |body| applyPublishMode(Q, q, body);
    }
    if (childBodyAny(block, &.{ "durability", "durabilityQos" })) |body| applyDurability(Q, q, body);
    if (childBodyAny(block, &.{ "history", "historyQos" })) |body| applyHistory(@TypeOf(q.history), &q.history, body);
    if (childBodyAny(block, &.{ "resource_limits", "resourceLimits", "resourceLimitsQos" })) |body|
        applyResourceLimits(@TypeOf(q.resource_limits), &q.resource_limits, body);
    if (childBodyAny(block, &.{ "durabilityService", "durability_service" })) |body| {
        q.durability_service.enabled = true;
        if (childBodyAny(body, &.{ "service_cleanup_delay", "serviceCleanupDelay", "cleanup_delay" })) |delay| {
            if (parseDuration(delay)) |duration| q.durability_service.cleanup_delay = duration;
        }
        if (childBodyAny(body, &.{ "history", "historyQos" })) |history| {
            applyHistory(@TypeOf(q.durability_service.history), &q.durability_service.history, history);
        }
        if (childText(body, "max_samples")) |text| {
            if (parseU32(text)) |value| q.durability_service.max_samples = value;
        }
        if (childText(body, "max_instances")) |text| {
            if (parseU32(text)) |value| q.durability_service.max_instances = value;
        }
        if (childText(body, "max_samples_per_instance")) |text| {
            if (parseU32(text)) |value| q.durability_service.max_samples_per_instance = value;
        }
    }
    if (childBodyAny(block, &.{"deadline"})) |body| {
        if (childBody(body, "period")) |period| {
            if (parseDuration(period)) |duration| q.deadline = duration;
        }
    }
    if (childBodyAny(block, &.{ "latencyBudget", "latency_budget" })) |body| {
        if (childBody(body, "duration")) |duration_body| {
            if (parseDuration(duration_body)) |duration| q.latency_budget = duration;
        }
    }
    if (comptime @hasField(Q, "lifespan")) {
        if (childBodyAny(block, &.{"lifespan"})) |body| {
            if (childBody(body, "duration")) |duration_body| {
                if (parseDuration(duration_body)) |duration| q.lifespan = duration;
            }
        }
    }
    if (comptime @hasField(Q, "liveliness")) {
        if (childBodyAny(block, &.{ "liveliness", "livelinessQos" })) |body| applyLiveliness(Q, q, body);
    }
    if (childBodyAny(block, &.{ "ownership", "ownershipQos" })) |body| {
        if (childText(body, "kind")) |kind| {
            if (containsIgnoreCase(kind, "EXCLUSIVE")) {
                q.ownership = .exclusive;
            } else if (containsIgnoreCase(kind, "SHARED")) {
                q.ownership = .shared;
            }
        }
    }
    if (comptime @hasField(Q, "ownership_strength")) {
        if (childBodyAny(block, &.{ "ownershipStrength", "ownership_strength" })) |body| {
            if (childText(body, "value")) |text| {
                if (parseI32(text)) |value| q.ownership_strength = value;
            }
        }
    }
    if (childBodyAny(block, &.{ "destinationOrder", "destination_order" })) |body| {
        if (childText(body, "kind")) |kind| {
            if (containsIgnoreCase(kind, "BY_SOURCE_TIMESTAMP")) {
                q.destination_order = .source;
            } else if (containsIgnoreCase(kind, "BY_RECEPTION_TIMESTAMP")) {
                q.destination_order = .reception;
            }
        }
    }
    if (comptime @hasField(Q, "presentation")) {
        if (childBodyAny(block, &.{"presentation"})) |body| applyPresentation(Q, q, body);
    }
    if (comptime @hasField(Q, "partition")) {
        if (childBodyAny(block, &.{"partition"})) |body| {
            if (try parsePartition(alloc, body)) |names| q.partition = names;
        }
    }
    if (comptime @hasField(Q, "user_data")) {
        if (childBodyAny(block, &.{ "userData", "user_data" })) |body| {
            if (try parseOctets(alloc, body)) |bytes| q.user_data = bytes;
        }
    }
    if (childBodyAny(block, &.{ "topicData", "topic_data" })) |body| {
        if (try parseOctets(alloc, body)) |bytes| q.topic_data = bytes;
    }
    if (comptime @hasField(Q, "group_data")) {
        if (childBodyAny(block, &.{ "groupData", "group_data" })) |body| {
            if (try parseOctets(alloc, body)) |bytes| q.group_data = bytes;
        }
    }
    if (comptime @hasField(Q, "disable_positive_acks")) {
        if (childBodyAny(block, &.{ "disablePositiveAcks", "disable_positive_acks" })) |body| {
            if (childText(body, "enabled")) |text| {
                if (parseBool(text)) |value| q.disable_positive_acks = value;
            }
        }
    }
    if (comptime @hasField(Q, "time_based_filter")) {
        if (childBodyAny(block, &.{ "timeBasedFilter", "time_based_filter" })) |body| {
            if (childBodyAny(body, &.{ "minimum_separation", "minimumSeparation" })) |separation| {
                if (parseDuration(separation)) |duration| q.time_based_filter = duration;
            }
        }
    }
    if (comptime @hasField(Q, "transport_priority")) {
        if (childBodyAny(block, &.{ "transportPriority", "transport_priority" })) |body| {
            if (childText(body, "value")) |text| {
                if (parseI32(text)) |value| q.transport_priority = value;
            }
        }
    }
    if (comptime @hasField(Q, "data_representation")) {
        if (childBodyAny(block, &.{ "dataRepresentation", "data_representation" })) |body| {
            if (childText(body, "value")) |text| {
                if (containsIgnoreCase(text, "XCDR2")) {
                    q.data_representation = 2;
                } else if (containsIgnoreCase(text, "XCDR1")) {
                    q.data_representation = 0;
                }
            }
        }
    }
    if (comptime @hasField(Q, "type_consistency")) {
        if (childBodyAny(block, &.{ "typeConsistency", "type_consistency" })) |body| {
            applyTypeConsistency(&q.type_consistency, body);
        }
    }
}

fn parseWriter(alloc: std.mem.Allocator, body: []const u8) Error!qos.WriterQos {
    var out = qos.WriterQos{};
    if (childBody(body, "qos")) |qos_block| {
        try applyCommonPolicies(alloc, &out, qos_block);
    }
    // FastDDS `publisher` profiles carry the topic history/resource limits in
    // a nested <topic> element.
    if (childBody(body, "topic")) |topic_block| {
        if (childBodyAny(topic_block, &.{ "historyQos", "history" })) |history| {
            applyHistory(@TypeOf(out.history), &out.history, history);
        }
        if (childBodyAny(topic_block, &.{ "resourceLimitsQos", "resourceLimits", "resource_limits" })) |limits| {
            applyResourceLimits(@TypeOf(out.resource_limits), &out.resource_limits, limits);
        }
    }
    return out;
}

fn parseReader(alloc: std.mem.Allocator, body: []const u8) Error!qos.ReaderQos {
    var out = qos.ReaderQos{};
    if (childBody(body, "qos")) |qos_block| {
        try applyCommonPolicies(alloc, &out, qos_block);
    }
    if (childBody(body, "topic")) |topic_block| {
        if (childBodyAny(topic_block, &.{ "historyQos", "history" })) |history| {
            applyHistory(@TypeOf(out.history), &out.history, history);
        }
        if (childBodyAny(topic_block, &.{ "resourceLimitsQos", "resourceLimits", "resource_limits" })) |limits| {
            applyResourceLimits(@TypeOf(out.resource_limits), &out.resource_limits, limits);
        }
    }
    return out;
}

fn parseTopic(alloc: std.mem.Allocator, body: []const u8) Error!topic_mod.TopicQos {
    var out = topic_mod.TopicQos{};
    if (childBody(body, "qos")) |qos_block| {
        try applyCommonPolicies(alloc, &out, qos_block);
    }
    return out;
}

const ProfileKind = enum { writer, reader, topic };

const ProfileTags = [_]struct { tag: []const u8, kind: ProfileKind }{
    .{ .tag = "data_writer", .kind = .writer },
    .{ .tag = "publisher", .kind = .writer },
    .{ .tag = "data_reader", .kind = .reader },
    .{ .tag = "subscriber", .kind = .reader },
    .{ .tag = "topic", .kind = .topic },
};

pub const Profiles = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    writers: std.StringHashMapUnmanaged(qos.WriterQos) = .empty,
    readers: std.StringHashMapUnmanaged(qos.ReaderQos) = .empty,
    topics: std.StringHashMapUnmanaged(topic_mod.TopicQos) = .empty,
    participants: std.StringHashMapUnmanaged(ParticipantProfile) = .empty,
    transports: std.StringHashMapUnmanaged(TransportDescriptor) = .empty,
    default_writer: ?[]const u8 = null,
    default_reader: ?[]const u8 = null,
    default_participant: ?[]const u8 = null,

    /// Parse every writer/reader/topic/participant profile in `xml`.
    /// Malformed policy values return `error.InvalidProfile`; unknown
    /// elements are ignored.
    pub fn init(gpa: std.mem.Allocator, xml: []const u8) Error!Profiles {
        var self = Profiles{ .gpa = gpa, .arena = std.heap.ArenaAllocator.init(gpa) };
        errdefer {
            self.writers.deinit(gpa);
            self.readers.deinit(gpa);
            self.topics.deinit(gpa);
            self.participants.deinit(gpa);
            self.transports.deinit(gpa);
            self.arena.deinit();
        }
        const alloc = self.arena.allocator();
        for (ProfileTags) |entry| {
            var pos: usize = 0;
            while (findElement(xml, entry.tag, pos)) |element| {
                pos = element.end;
                const open_tag = xml[element.open_start..element.body_start];
                const name = attribute(open_tag, "profile_name") orelse continue;
                const name_copy = try alloc.dupe(u8, name);
                const is_default = if (attribute(open_tag, "is_default_profile")) |value|
                    parseBool(value) orelse false
                else
                    false;
                const body = xml[element.body_start..element.body_end];
                switch (entry.kind) {
                    .writer => {
                        try self.writers.put(self.gpa, name_copy, try parseWriter(alloc, body));
                        if (is_default) self.default_writer = name_copy;
                    },
                    .reader => {
                        try self.readers.put(self.gpa, name_copy, try parseReader(alloc, body));
                        if (is_default) self.default_reader = name_copy;
                    },
                    .topic => {
                        try self.topics.put(self.gpa, name_copy, try parseTopic(alloc, body));
                    },
                }
            }
        }
        try self.parseTransportDescriptors(xml, alloc);
        try self.parseParticipants(xml, alloc);
        return self;
    }

    fn parseTransportDescriptors(self: *Profiles, xml: []const u8, alloc: std.mem.Allocator) Error!void {
        var pos: usize = 0;
        while (findElement(xml, "transport_descriptors", pos)) |block| {
            pos = block.end;
            const body = xml[block.body_start..block.body_end];
            var descriptor_pos: usize = 0;
            while (findElement(body, "transport_descriptor", descriptor_pos)) |element| {
                descriptor_pos = element.end;
                const descriptor_body = body[element.body_start..element.body_end];
                const id = childText(descriptor_body, "transport_id") orelse continue;
                const id_copy = try alloc.dupe(u8, id);
                var descriptor = TransportDescriptor{
                    .id = id_copy,
                    .kind = if (childText(descriptor_body, "type")) |text| parseTransportKind(text) else .unknown,
                };
                if (childBody(descriptor_body, "interfaceWhiteList")) |whitelist| {
                    const lists = try parseAddressList(alloc, whitelist);
                    descriptor.interfaces_v4 = lists.v4;
                    descriptor.interfaces_v6 = lists.v6;
                }
                if (childText(descriptor_body, "sendBufferSize")) |text| descriptor.send_buffer_bytes = parseU32(text);
                if (childText(descriptor_body, "receiveBufferSize")) |text| descriptor.receive_buffer_bytes = parseU32(text);
                if (childText(descriptor_body, "maxMessageSize")) |text| descriptor.max_message_size = parseU32(text);
                if (childText(descriptor_body, "TTL")) |text| {
                    if (std.fmt.parseInt(u8, text, 10)) |value| descriptor.ttl = value else |_| {}
                }
                if (childText(descriptor_body, "non_blocking_send")) |text| descriptor.non_blocking_send = parseBool(text);
                if (childBody(descriptor_body, "listening_ports")) |ports| descriptor.listening_ports = try parsePortList(alloc, ports);
                if (childBody(descriptor_body, "tls")) |tls| descriptor.tls = try parseTlsFiles(alloc, tls);
                try self.transports.put(self.gpa, id_copy, descriptor);
            }
        }
    }

    fn parseParticipants(self: *Profiles, xml: []const u8, alloc: std.mem.Allocator) Error!void {
        var pos: usize = 0;
        while (findElement(xml, "participant", pos)) |element| {
            pos = element.end;
            const open_tag = xml[element.open_start..element.body_start];
            const name = attribute(open_tag, "profile_name") orelse continue;
            const name_copy = try alloc.dupe(u8, name);
            const body = xml[element.body_start..element.body_end];
            var profile = try parseParticipantProfile(alloc, body);
            profile.name = name_copy;
            try self.participants.put(self.gpa, name_copy, profile);
            const is_default = if (attribute(open_tag, "is_default_profile")) |value|
                parseBool(value) orelse false
            else
                false;
            if (is_default) self.default_participant = name_copy;
        }
    }

    pub fn deinit(self: *Profiles) void {
        self.writers.deinit(self.gpa);
        self.readers.deinit(self.gpa);
        self.topics.deinit(self.gpa);
        self.participants.deinit(self.gpa);
        self.transports.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn writer(self: *const Profiles, name: []const u8) ?qos.WriterQos {
        return self.writers.get(name);
    }

    pub fn reader(self: *const Profiles, name: []const u8) ?qos.ReaderQos {
        return self.readers.get(name);
    }

    pub fn topic(self: *const Profiles, name: []const u8) ?topic_mod.TopicQos {
        return self.topics.get(name);
    }

    pub fn participant(self: *const Profiles, name: []const u8) ?ParticipantProfile {
        return self.participants.get(name);
    }

    pub fn transport(self: *const Profiles, id: []const u8) ?TransportDescriptor {
        return self.transports.get(id);
    }

    pub fn defaultWriter(self: *const Profiles) ?qos.WriterQos {
        const name = self.default_writer orelse return null;
        return self.writers.get(name);
    }

    pub fn defaultReader(self: *const Profiles) ?qos.ReaderQos {
        const name = self.default_reader orelse return null;
        return self.readers.get(name);
    }

    pub fn defaultParticipant(self: *const Profiles) ?ParticipantProfile {
        const name = self.default_participant orelse return null;
        return self.participants.get(name);
    }
};

const testing = std.testing;

fn expectNanosClose(actual: types.Duration, expected: i64) !void {
    const difference = actual.toNanos() - expected;
    try testing.expect(difference >= -1 and difference <= 1);
}

const sample_profiles =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<dds>
    \\  <profiles>
    \\    <data_writer profile_name="reliable_writer" is_default_profile="true">
    \\      <qos>
    \\        <reliability>
    \\          <kind>RELIABLE</kind>
    \\          <max_blocking_time><sec>0</sec><nanosec>250000000</nanosec></max_blocking_time>
    \\        </reliability>
    \\        <publishMode><kind>ASYNCHRONOUS_PUBLISH_MODE</kind></publishMode>
    \\        <durability><kind>TRANSIENT_LOCAL</kind></durability>
    \\        <deadline><period><sec>1</sec><nanosec>500000000</nanosec></period></deadline>
    \\        <latencyBudget><duration><sec>0</sec><nanosec>2000000</nanosec></duration></latencyBudget>
    \\        <lifespan><duration><sec>3</sec><nanosec>0</nanosec></duration></lifespan>
    \\        <liveliness>
    \\          <kind>MANUAL_BY_TOPIC</kind>
    \\          <lease_duration><sec>2</sec><nanosec>0</nanosec></lease_duration>
    \\        </liveliness>
    \\        <partition><names><name>alpha</name><name>beta</name></names></partition>
    \\        <userData><value>01.02.03</value></userData>
    \\        <topicData><value>04.05.06</value></topicData>
    \\        <groupData><value>07.08.09</value></groupData>
    \\        <disablePositiveAcks><enabled>true</enabled></disablePositiveAcks>
    \\        <ownership><kind>EXCLUSIVE</kind></ownership>
    \\        <ownershipStrength><value>9</value></ownershipStrength>
    \\        <destinationOrder><kind>BY_SOURCE_TIMESTAMP</kind></destinationOrder>
    \\        <transportPriority><value>3</value></transportPriority>
    \\        <dataRepresentation><value>XCDR2_DATA_REPRESENTATION</value></dataRepresentation>
    \\        <history><kind>KEEP_LAST</kind><depth>7</depth></history>
    \\        <resourceLimits>
    \\          <max_samples>100</max_samples>
    \\          <max_instances>5</max_instances>
    \\          <max_samples_per_instance>20</max_samples_per_instance>
    \\        </resourceLimits>
    \\      </qos>
    \\    </data_writer>
    \\    <data_reader profile_name="strict_reader">
    \\      <qos>
    \\        <reliability><kind>BEST_EFFORT</kind></reliability>
    \\        <timeBasedFilter>
    \\          <minimum_separation><sec>0</sec><nanosec>5000000</nanosec></minimum_separation>
    \\        </timeBasedFilter>
    \\        <typeConsistency>
    \\          <kind>DISALLOW_TYPE_COERCION</kind>
    \\          <ignore_sequence_bounds>true</ignore_sequence_bounds>
    \\          <ignore_string_bounds>true</ignore_string_bounds>
    \\          <ignore_member_names>false</ignore_member_names>
    \\          <prevent_type_widening>true</prevent_type_widening>
    \\          <force_type_validation>true</force_type_validation>
    \\        </typeConsistency>
    \\      </qos>
    \\    </data_reader>
    \\    <topic profile_name="topic_profile">
    \\      <qos>
    \\        <durability><kind>TRANSIENT_LOCAL</kind></durability>
    \\        <deadline><period><sec>0</sec><nanosec>100000000</nanosec></period></deadline>
    \\        <history><kind>KEEP_ALL</kind></history>
    \\        <resourceLimits><max_samples>77</max_samples></resourceLimits>
    \\        <topicData><value>0A.0B</value></topicData>
    \\      </qos>
    \\    </topic>
    \\    <publisher profile_name="publisher_profile">
    \\      <qos>
    \\        <reliability><kind>BEST_EFFORT</kind></reliability>
    \\        <publishMode><kind>SYNCHRONOUS_PUBLISH_MODE</kind></publishMode>
    \\      </qos>
    \\      <topic>
    \\        <historyQos><kind>KEEP_ALL</kind></historyQos>
    \\        <resourceLimitsQos><max_samples>42</max_samples></resourceLimitsQos>
    \\      </topic>
    \\    </publisher>
    \\  </profiles>
    \\</dds>
;

test "qos profiles: parse FastDDS writer and reader profiles" {
    var profiles = try Profiles.init(testing.allocator, sample_profiles);
    defer profiles.deinit();

    const writer = profiles.writer("reliable_writer") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(qos.ReliabilityKind.reliable, writer.reliability.kind);
    try testing.expectEqual(qos.PublishMode.asynchronous, writer.publish_mode);
    try expectNanosClose(writer.reliability.max_blocking_time, 250 * std.time.ns_per_ms);
    try testing.expectEqual(qos.DurabilityKind.transient_local, writer.durability.kind);
    try expectNanosClose(writer.deadline, 1_500 * std.time.ns_per_ms);
    try expectNanosClose(writer.latency_budget, 2 * std.time.ns_per_ms);
    try expectNanosClose(writer.lifespan, 3 * std.time.ns_per_s);
    try testing.expectEqual(qos.LivelinessKind.manual_by_topic, writer.liveliness.kind);
    try expectNanosClose(writer.liveliness.lease_duration, 2 * std.time.ns_per_s);
    try testing.expectEqualStrings("alpha,beta", writer.partition);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, writer.user_data);
    try testing.expectEqualSlices(u8, &.{ 4, 5, 6 }, writer.topic_data);
    try testing.expectEqualSlices(u8, &.{ 7, 8, 9 }, writer.group_data);
    try testing.expect(writer.disable_positive_acks);
    try testing.expectEqual(qos.OwnershipKind.exclusive, writer.ownership);
    try testing.expectEqual(@as(i32, 9), writer.ownership_strength);
    try testing.expectEqual(qos.DestinationOrderKind.source, writer.destination_order);
    try testing.expectEqual(@as(i32, 3), writer.transport_priority);
    try testing.expectEqual(@as(u16, 2), writer.data_representation);
    try testing.expectEqual(qos.HistoryKind.keep_last, writer.history.kind);
    try testing.expectEqual(@as(i32, 7), writer.history.depth);
    try testing.expectEqual(@as(u32, 100), writer.resource_limits.max_samples);
    try testing.expectEqual(@as(u32, 5), writer.resource_limits.max_instances);
    try testing.expectEqual(@as(u32, 20), writer.resource_limits.max_samples_per_instance);

    const reader = profiles.reader("strict_reader") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(qos.ReliabilityKind.best_effort, reader.reliability.kind);
    try expectNanosClose(reader.time_based_filter, 5 * std.time.ns_per_ms);
    try testing.expectEqual(qos.TypeConsistency.Kind.disallow_type_coercion, reader.type_consistency.kind);
    try testing.expect(reader.type_consistency.ignore_sequence_bounds);
    try testing.expect(reader.type_consistency.ignore_string_bounds);
    try testing.expect(!reader.type_consistency.ignore_member_names);
    try testing.expect(reader.type_consistency.prevent_type_widening);
    try testing.expect(reader.type_consistency.force_type_validation);

    // FastDDS `publisher` profiles also carry topic history/resource limits.
    const publisher = profiles.writer("publisher_profile") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(qos.ReliabilityKind.best_effort, publisher.reliability.kind);
    try testing.expectEqual(qos.PublishMode.synchronous, publisher.publish_mode);
    try testing.expectEqual(qos.HistoryKind.keep_all, publisher.history.kind);
    try testing.expectEqual(@as(u32, 42), publisher.resource_limits.max_samples);

    const topic_qos = profiles.topic("topic_profile") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(qos.DurabilityKind.transient_local, topic_qos.durability.kind);
    try expectNanosClose(topic_qos.deadline, 100 * std.time.ns_per_ms);
    try testing.expectEqual(qos.HistoryKind.keep_all, topic_qos.history.kind);
    try testing.expectEqual(@as(u32, 77), topic_qos.resource_limits.max_samples);
    try testing.expectEqualSlices(u8, &.{ 10, 11 }, topic_qos.topic_data);

    try testing.expect(profiles.defaultWriter() != null);
    try testing.expect(profiles.defaultReader() == null);
    try testing.expect(profiles.writer("missing") == null);
    try testing.expect(profiles.topic("missing") == null);
}

test "qos profiles: duration infinity and malformed values" {
    const xml =
        \\<dds><profiles><data_writer profile_name="w"><qos>
        \\  <deadline><period>DURATION_INFINITY</period></deadline>
        \\  <lifespan><duration>DURATION_INFINITE_SEC</duration></lifespan>
        \\</qos></data_writer></profiles></dds>
    ;
    var profiles = try Profiles.init(testing.allocator, xml);
    defer profiles.deinit();
    const writer = profiles.writer("w") orelse return error.TestUnexpectedResult;
    try testing.expect(writer.deadline.isInfinite());
    try testing.expect(writer.lifespan.isInfinite());

    const bad =
        \\<dds><profiles><data_writer profile_name="w"><qos>
        \\  <userData><value>zz</value></userData>
        \\</qos></data_writer></profiles></dds>
    ;
    try testing.expectError(error.InvalidProfile, Profiles.init(testing.allocator, bad));
}

test "qos profiles: participant profiles and transport descriptors" {
    const xml =
        \\<dds>
        \\  <transport_descriptors>
        \\    <transport_descriptor>
        \\      <transport_id>udp4</transport_id>
        \\      <type>UDPv4</type>
        \\      <interfaceWhiteList><address>127.0.0.1</address><address>192.168.1.5</address></interfaceWhiteList>
        \\      <receiveBufferSize>4194304</receiveBufferSize>
        \\    </transport_descriptor>
        \\    <transport_descriptor>
        \\      <transport_id>udp6</transport_id>
        \\      <type>UDPv6</type>
        \\      <interfaceWhiteList><address>::1</address></interfaceWhiteList>
        \\    </transport_descriptor>
        \\    <transport_descriptor>
        \\      <transport_id>tcp4</transport_id>
        \\      <type>TCPv4</type>
        \\      <listening_ports><port>5100</port></listening_ports>
        \\      <tls>
        \\        <cert_chain_file>/tmp/cert.pem</cert_chain_file>
        \\        <private_key_file>/tmp/key.pem</private_key_file>
        \\        <verify_file>/tmp/ca.pem</verify_file>
        \\      </tls>
        \\    </transport_descriptor>
        \\  </transport_descriptors>
        \\  <profiles>
        \\    <participant profile_name="server" is_default_profile="true">
        \\      <domainId>42</domainId>
        \\      <rtps>
        \\        <name>profile-server</name>
        \\        <prefix>44.53.00.5f.45.50.52.4f.53.49.4d.41</prefix>
        \\        <participantID>7</participantID>
        \\        <listenSocketBufferSize>8388608</listenSocketBufferSize>
        \\        <userTransports><id>udp4</id><id>tcp4</id></userTransports>
        \\        <useBuiltinTransports>false</useBuiltinTransports>
        \\        <builtin>
        \\          <discovery_config>
        \\            <discoveryProtocol>SERVER</discoveryProtocol>
        \\            <leaseDuration><sec>5</sec></leaseDuration>
        \\            <leaseAnnouncement><sec>1</sec><nanosec>500000000</nanosec></leaseAnnouncement>
        \\          </discovery_config>
        \\          <metatrafficUnicastLocatorList>
        \\            <locator><udpv4><address>127.0.0.1</address><port>11811</port></udpv4></locator>
        \\          </metatrafficUnicastLocatorList>
        \\        </builtin>
        \\      </rtps>
        \\    </participant>
        \\    <participant profile_name="client">
        \\      <domainId>42</domainId>
        \\      <rtps>
        \\        <name>profile-client</name>
        \\        <userTransports><transport_id>udp4</transport_id></userTransports>
        \\        <builtin>
        \\          <discovery_config>
        \\            <discoveryProtocol>CLIENT</discoveryProtocol>
        \\            <discoveryServersList>
        \\              <RemoteServer prefix="44.53.00.5f.45.50.52.4f.53.49.4d.41">
        \\                <metatrafficUnicastLocatorList>
        \\                  <locator><udpv4><address>127.0.0.1</address><port>11811</port></udpv4></locator>
        \\                </metatrafficUnicastLocatorList>
        \\              </RemoteServer>
        \\            </discoveryServersList>
        \\          </discovery_config>
        \\          <initialPeersList>
        \\            <locator><udpv4><address>192.168.1.9</address><port>7410</port></udpv4></locator>
        \\          </initialPeersList>
        \\        </builtin>
        \\      </rtps>
        \\    </participant>
        \\  </profiles>
        \\</dds>
    ;
    var profiles = try Profiles.init(testing.allocator, xml);
    defer profiles.deinit();

    const udp4 = profiles.transport("udp4") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(TransportKind.udp_v4, udp4.kind);
    try testing.expectEqual(@as(usize, 2), udp4.interfaces_v4.len);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &udp4.interfaces_v4[0]);
    try testing.expectEqualSlices(u8, &.{ 192, 168, 1, 5 }, &udp4.interfaces_v4[1]);
    try testing.expectEqual(@as(?u32, 4194304), udp4.receive_buffer_bytes);

    const udp6 = profiles.transport("udp6") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(TransportKind.udp_v6, udp6.kind);
    try testing.expectEqual(@as(usize, 1), udp6.interfaces_v6.len);
    try testing.expectEqualSlices(u8, &([_]u8{0} ** 15 ++ [_]u8{1}), &udp6.interfaces_v6[0]);

    const tcp4 = profiles.transport("tcp4") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(TransportKind.tcp_v4, tcp4.kind);
    try testing.expectEqualSlices(u16, &.{5100}, tcp4.listening_ports);
    try testing.expectEqualStrings("/tmp/cert.pem", tcp4.tls.?.cert_chain_file);
    try testing.expectEqualStrings("/tmp/key.pem", tcp4.tls.?.private_key_file);
    try testing.expectEqualStrings("/tmp/ca.pem", tcp4.tls.?.verify_file);

    const server = profiles.participant("server") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?u32, 42), server.domain_id);
    try testing.expectEqualStrings("profile-server", server.rtps_name);
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x53, 0x00, 0x5f, 0x45, 0x50, 0x52, 0x4f, 0x53, 0x49, 0x4d, 0x41 }, &server.guid_prefix.?);
    try testing.expectEqual(@as(?u16, 7), server.participant_id);
    try testing.expectEqual(@as(?u32, 8388608), server.receive_buffer_bytes);
    try testing.expectEqual(@as(usize, 2), server.user_transports.len);
    try testing.expectEqualStrings("udp4", server.user_transports[0]);
    try testing.expectEqualStrings("tcp4", server.user_transports[1]);
    try testing.expectEqual(@as(?bool, false), server.use_builtin_transports);
    try testing.expectEqual(DiscoveryProtocol.server, server.discovery_protocol.?);
    try testing.expectEqual(@as(?u64, 5000), server.lease_duration_ms);
    try testing.expectEqual(@as(?u64, 1500), server.announce_interval_ms);
    try testing.expectEqual(@as(usize, 1), server.metatraffic_unicast.len);
    try testing.expectEqual(@as(u16, 11811), server.metatraffic_unicast[0].port);
    try testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, &server.metatraffic_unicast[0].ip);

    const client = profiles.participant("client") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(DiscoveryProtocol.client, client.discovery_protocol.?);
    // FastDDS 2.6 writes <transport_id> inside <userTransports> even though
    // the XSD spells the entry <id>; both forms are accepted.
    try testing.expectEqual(@as(usize, 1), client.user_transports.len);
    try testing.expectEqualStrings("udp4", client.user_transports[0]);
    try testing.expectEqual(@as(usize, 1), client.discovery_servers.len);
    try testing.expectEqual(@as(u16, 11811), client.discovery_servers[0].port);
    try testing.expectEqualSlices(u8, &.{ 0x44, 0x53, 0x00, 0x5f, 0x45, 0x50, 0x52, 0x4f, 0x53, 0x49, 0x4d, 0x41 }, &client.discovery_server_prefixes[0].bytes);
    try testing.expectEqual(@as(usize, 1), client.initial_peers.len);
    try testing.expectEqual(@as(u16, 7410), client.initial_peers[0].port);
    try testing.expectEqualSlices(u8, &.{ 192, 168, 1, 9 }, &client.initial_peers[0].ip);

    try testing.expectEqualStrings("server", profiles.defaultParticipant().?.name);
    try testing.expect(profiles.participant("missing") == null);
    try testing.expect(profiles.transport("missing") == null);
}

test "fuzz: random QoS profile documents do not panic" {
    var prng = std.Random.DefaultPrng.init(0x71706f73);
    const random = prng.random();
    var buf: [512]u8 = undefined;
    var iter: usize = 0;
    while (iter < 2000) : (iter += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        random.bytes(buf[0..len]);
        var profiles = Profiles.init(testing.allocator, buf[0..len]) catch continue;
        profiles.deinit();
    }
}
