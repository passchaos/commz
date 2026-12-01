const std = @import("std");
const ddsz = @import("ddsz");
const cdr = ddsz.cdr;
const ros2_imu = @import("interop/ros2_msg/imu.zig");
const autoid_peer = @import("interop/autoid/peer.zig");
const collections_peer = @import("interop/collections/peer.zig");
const profile_peer = @import("interop/fastcdr_profile/peer.zig");

pub const InteropSample = struct {
    seq: u32,
    key: u32,
    baggage: [8]u8,
};

/// Keyed interop sample shared with FastDDS (`ddsz/keyed`, `KeyedSample`).
/// `id` is the DDS key.
pub const KeyedInteropSample = struct {
    id: u32,
    seq: u32,
};

pub const InteropSelector = enum(u32) { num, payload, text };
pub const InteropPayload = struct { value: u32 };
pub const InteropUnion = union(InteropSelector) {
    num: u32,
    payload: InteropPayload,
    text: cdr.Str,
};

pub const InteropAppendableInner = struct { id: u32, value: u32 };
pub const InteropAppendable = ddsz.dds.xtypes.AppendableNamed(InteropAppendableInner, "oracle::AppendableSample");
pub const InteropMutableInner = struct { id: u32, value: u32 };
pub const InteropMutable = ddsz.dds.xtypes.MutableNamed(InteropMutableInner, "oracle::MutableSample");
pub const InteropOptional = struct { maybe: ?u32, always: u32 };

/// Appendable enums for the recursive-assignability check: the writer knows
/// RED/GREEN/BLUE, the reader only RED/GREEN, and both type names differ.
pub const InteropColor = enum(u32) { RED, GREEN, BLUE };
pub const InteropAppendableColor = ddsz.dds.xtypes.AppendableEnum(InteropColor, "oracle::AppendableColor");
pub const InteropEnumSample = struct { id: u32, color: InteropAppendableColor };
pub const InteropShortColor = enum(u32) { RED, GREEN };
pub const InteropShortAppendableColor = ddsz.dds.xtypes.AppendableEnum(InteropShortColor, "oracle::AppendableShortColor");
pub const InteropShortEnumSample = struct { id: u32, color: InteropShortAppendableColor };

/// Unions whose only difference is the nested appendable enum member type.
pub const InteropUnionSelector = enum(u32) { num, color };
pub const InteropUnionFull = union(InteropUnionSelector) { num: u32, color: InteropAppendableColor };
pub const InteropUnionShort = union(InteropUnionSelector) { num: u32, color: InteropShortAppendableColor };

/// Extensible-union interop fixture shared with CycloneDDS.
pub const ExtFinalChoicePayload = union(enum) {
    one: i32,
    other: f64,
};
pub const ExtFinalChoice = struct {
    pub const xtypes_union = ddsz.UnionInfo{
        .discriminator = i32,
        .name = "ddsz::interop::FinalChoice",
        .cases = &.{
            .{ .field = "one", .labels = &.{1} },
            .{ .field = "other", .is_default = true },
        },
    };
    discriminator: i32,
    payload: ExtFinalChoicePayload,
};
pub const ExtAppendableChoicePayload = union(enum) {
    one: i32,
    other: cdr.Str,
};
pub const ExtAppendableChoice = struct {
    pub const xtypes_union = ddsz.UnionInfo{
        .discriminator = i32,
        .extensibility = .appendable,
        .name = "ddsz::interop::AppendableChoice",
        .cases = &.{
            .{ .field = "one", .labels = &.{1} },
            .{ .field = "other", .is_default = true },
        },
    };
    discriminator: i32,
    payload: ExtAppendableChoicePayload,
};
pub const ExtUnionSample = struct {
    seq: u32,
    f: ExtFinalChoice,
    a: ExtAppendableChoice,
};

/// Appendable type-evolution fixture: V2 adds a defaulted member that V1
/// writers do not serialize.
pub const EvolvedV1 = ddsz.AppendableNamed(struct { first: i32 }, "demo::Evolved");
pub const EvolvedV2Inner = struct {
    first: i32,
    second: i32 = 9,

    pub fn xtypesDefaultValue() @This() {
        return .{ .first = 0, .second = 9 };
    }
    pub const xtypes_member_defaults = .{ .second = @as(i32, 9) };
};
pub const EvolvedV2 = ddsz.AppendableNamed(EvolvedV2Inner, "demo::Evolved");

/// Map sample used by the FastDDS map interop fixture.
pub const InteropAttrMap = ddsz.dds.xtypes.Map(cdr.Str, u32, 0);
pub const InteropMapSample = struct { id: u32, attrs: InteropAttrMap };

/// IDL bitset matching the fastddsgen reference in the interop fixture:
///   bitset MyBitset { bitfield<3> a; bitfield<1> b; bitfield<4>;
///                     bitfield<10> c; bitfield<12, short> d, e, f; };
pub const InteropBitset = struct {
    a: i8,
    b: bool,
    c: u16,
    d: i16,
    e: i16,
    f: i16,
    pub const xtypes_bitset_fields = .{
        .{ .name = "a", .bits = 3 },
        .{ .name = "b", .bits = 1 },
        .{ .name = "", .bits = 4 },
        .{ .name = "c", .bits = 10 },
        .{ .name = "d", .bits = 12 },
        .{ .name = "e", .bits = 12 },
        .{ .name = "f", .bits = 12 },
    };
};

pub const InteropBitsetSample = struct {
    seq: u32,
    flags: InteropBitset,
};

/// A prefix of `InteropBitset`: the reader expects fewer trailing bitfields.
/// The root structs are final with identical member ids; recursive
/// assignability resolves the nested bitset types.
pub const InteropBitsetShort = struct {
    a: i8,
    b: bool,
    pub const xtypes_bitset_fields = .{
        .{ .name = "a", .bits = 3 },
        .{ .name = "b", .bits = 1 },
    };
};

pub const InteropBitsetShortSample = struct {
    seq: u32,
    flags: InteropBitsetShort,
};

fn bitsetForSeq(seq: u32) InteropBitset {
    return .{
        .a = @intCast(seq & 0x7),
        .b = (seq & 0x8) != 0,
        .c = @intCast(seq & 0x3FF),
        .d = @intCast(seq & 0xFFF),
        .e = @intCast((seq * 3) & 0xFFF),
        .f = @intCast((seq * 5) & 0xFFF),
    };
}

fn bitsetMatches(seq: u32, value: InteropBitset) bool {
    const expected = bitsetForSeq(seq);
    return value.a == expected.a and
        value.b == expected.b and
        value.c == expected.c and
        value.d == expected.d and
        value.e == expected.e and
        value.f == expected.f;
}

fn usage() void {
    std.debug.print(
        \\usage: ddsz-tool <listen|announce> [domain] [seconds]
        \\  listen    discover participants and print them
        \\  announce  announce a participant and stay alive
        \\
    , .{});
}

fn readFile(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0);
    defer _ = std.os.linux.close(fd);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try std.posix.read(fd, &buf);
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

fn decodeB64Env(init: std.process.Init.Minimal, allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    const text = std.process.Environ.getPosix(init.environ, name) orelse return null;
    const decoder = std.base64.standard.Decoder;
    const size = try decoder.calcSizeForSlice(text);
    const buf = try allocator.alloc(u8, size);
    errdefer allocator.free(buf);
    try decoder.decode(buf, text);
    return buf;
}

fn reliabilityName(kind: ddsz.dds.qos.ReliabilityKind) []const u8 {
    return switch (kind) {
        .best_effort => "BEST_EFFORT",
        .reliable => "RELIABLE",
    };
}

fn durabilityName(kind: ddsz.dds.qos.DurabilityKind) []const u8 {
    return switch (kind) {
        .volatile_ => "VOLATILE",
        .transient_local => "TRANSIENT_LOCAL",
        .transient => "TRANSIENT",
        .persistent => "PERSISTENT",
    };
}

fn livelinessName(kind: ddsz.dds.qos.LivelinessKind) []const u8 {
    return switch (kind) {
        .automatic => "AUTOMATIC",
        .manual_by_participant => "MANUAL_BY_PARTICIPANT",
        .manual_by_topic => "MANUAL_BY_TOPIC",
    };
}

fn publishModeName(mode: ddsz.dds.qos.PublishMode) []const u8 {
    return switch (mode) {
        .adaptive => "ADAPTIVE",
        .synchronous => "SYNCHRONOUS",
        .asynchronous => "ASYNCHRONOUS",
    };
}

/// Print a duration as `sec.nanosec`, rounding the RTPS 2^-32 fraction to the
/// nearest nanosecond so values parsed from XML round-trip exactly.
fn printQosDuration(duration: ddsz.Duration) void {
    if (duration.isInfinite()) {
        std.debug.print("INFINITE", .{});
        return;
    }
    const fraction: u64 = duration.fraction;
    const rounded: u64 = (fraction * std.time.ns_per_s + (1 << 31)) >> 32;
    const nanos: i64 = @as(i64, duration.seconds) * std.time.ns_per_s + @as(i64, @intCast(rounded));
    const seconds: u64 = @intCast(@divTrunc(nanos, std.time.ns_per_s));
    const fraction_ns: u64 = @intCast(@mod(nanos, std.time.ns_per_s));
    std.debug.print("{d}.{d:0>9}", .{ seconds, fraction_ns });
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.page_allocator;

    var args_it = init.args.iterate();
    _ = args_it.next(); // argv[0]
    const mode = args_it.next() orelse {
        usage();
        return error.InvalidArguments;
    };
    if (std.mem.eql(u8, mode, "qos-profile")) {
        const profile = args_it.next() orelse return error.InvalidArguments;
        const xml = std.process.Environ.getPosix(init.environ, "DDSZ_QOS_PROFILE_XML") orelse {
            std.debug.print("DDSZ_QOS_PROFILE_XML is not set\n", .{});
            return error.InvalidArguments;
        };
        var profiles = ddsz.dds.qos_profiles.Profiles.init(allocator, xml) catch |err| {
            std.debug.print("parse QoS profile document: {t}\n", .{err});
            return err;
        };
        defer profiles.deinit();
        const writer_qos = profiles.writer(profile) orelse {
            std.debug.print("profile not found\n", .{});
            return error.InvalidArguments;
        };
        std.debug.print("writer reliability={s} max_block=", .{reliabilityName(writer_qos.reliability.kind)});
        printQosDuration(writer_qos.reliability.max_blocking_time);
        std.debug.print(" durability={s} deadline=", .{durabilityName(writer_qos.durability.kind)});
        printQosDuration(writer_qos.deadline);
        std.debug.print(" latency=", .{});
        printQosDuration(writer_qos.latency_budget);
        std.debug.print(" lifespan=", .{});
        printQosDuration(writer_qos.lifespan);
        std.debug.print(" liveliness={s} lease=", .{livelinessName(writer_qos.liveliness.kind)});
        printQosDuration(writer_qos.liveliness.lease_duration);
        std.debug.print(" user_data=", .{});
        for (writer_qos.user_data, 0..) |byte, index| {
            if (index != 0) std.debug.print(",", .{});
            std.debug.print("{d}", .{byte});
        }
        std.debug.print(" dpa={s} publish_mode={s}\n", .{
            if (writer_qos.disable_positive_acks) "true" else "false",
            publishModeName(writer_qos.publish_mode),
        });
        return;
    }

    const domain: u32 = if (args_it.next()) |arg| try std.fmt.parseInt(u32, arg, 10) else 0;
    const seconds: u64 = if (args_it.next()) |arg| try std.fmt.parseInt(u64, arg, 10) else 5;

    if (std.mem.eql(u8, mode, "dump")) {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try ddsz.discovery.spdp.writeParticipantData(allocator, &buf, .{
            .guid_prefix = .{ .bytes = .{ 0x5a, 0x5a, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 } },
            .lease_duration = ddsz.Duration.fromMillis(10000),
            .metatraffic_unicast = ddsz.Locator.udpV4(.{ 192, 168, 212, 103 }, 7410),
            .metatraffic_multicast = ddsz.Locator.udpV4(.{ 239, 255, 0, 1 }, 7400),
            .default_unicast = ddsz.Locator.udpV4(.{ 192, 168, 212, 103 }, 7411),
            .default_multicast = ddsz.Locator.udpV4(.{ 239, 255, 0, 1 }, 7401),
            .name = "ddsz-tool",
            .domain_id = 0,
        });
        for (buf.items) |b| std.debug.print("{x:0>2}", .{b});
        std.debug.print("\n", .{});
        return;
    }

    var interface_ip: [4]u8 = .{ 0, 0, 0, 0 };
    if (std.process.Environ.getPosix(init.environ, "DDSZ_IP")) |text| {
        var it = std.mem.splitScalar(u8, text, '.');
        var i: usize = 0;
        while (it.next()) |part| : (i += 1) {
            if (i >= 4) break;
            interface_ip[i] = std.fmt.parseInt(u8, part, 10) catch 0;
        }
    }
    // DDSZ_IP6=1 enables IPv6 on ::1; any other value is parsed as an IPv6
    // address (for example a link-local address on a multicast interface).
    const ipv6_loopback = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    var ipv6_addr: [16]u8 = ipv6_loopback;
    var use_ipv6 = false;
    if (std.process.Environ.getPosix(init.environ, "DDSZ_IP6")) |text| {
        use_ipv6 = true;
        if (!std.mem.eql(u8, text, "1")) {
            const parsed = std.Io.net.Ip6Address.parse(text, 0) catch null;
            if (parsed) |addr| ipv6_addr = addr.bytes;
        }
    }
    const multicast_v6 = std.process.Environ.getPosix(init.environ, "DDSZ_MULTICAST6") != null;

    // Optional RTPS-over-TCP listener and unicast bootstrap peer.
    const tcp_port: ?u16 = if (std.process.Environ.getPosix(init.environ, "DDSZ_TCP_PORT")) |text|
        std.fmt.parseInt(u16, text, 10) catch null
    else
        null;
    const tcp_only = std.process.Environ.getPosix(init.environ, "DDSZ_TCP_ONLY") != null;
    const tcp_dialect: ddsz.tcp.Dialect = if (std.process.Environ.getPosix(init.environ, "DDSZ_TCP_DIALECT")) |text|
        if (std.ascii.eqlIgnoreCase(text, "fastdds")) .fastdds else .cyclone
    else
        .cyclone;
    // Optional TLS 1.3 protection for every RTPS-over-TCP connection.
    const tls_cert = if (std.process.Environ.getPosix(init.environ, "DDSZ_TLS_CERT")) |path|
        readFile(allocator, path) catch null
    else
        null;
    const tls_key = if (std.process.Environ.getPosix(init.environ, "DDSZ_TLS_KEY")) |path|
        readFile(allocator, path) catch null
    else
        null;
    const tls_ca = if (std.process.Environ.getPosix(init.environ, "DDSZ_TLS_CA")) |path|
        readFile(allocator, path) catch null
    else
        null;
    var tls_chain: [1][]const u8 = undefined;
    const tcp_tls: ?ddsz.TcpTlsConfig = if (tls_cert != null and tls_key != null and tls_ca != null) blk: {
        tls_chain[0] = tls_cert.?;
        break :blk .{
            .certificate_chain = &tls_chain,
            .private_key_der = tls_key.?,
            .trusted_ca_der = tls_ca.?,
        };
    } else null;
    if (tcp_tls != null) {
        std.debug.print("tcp tls=1\n", .{});
    } else if (std.process.Environ.getPosix(init.environ, "DDSZ_TLS_CERT") != null) {
        std.debug.print("tcp tls config incomplete\n", .{});
    }
    const no_multicast = std.process.Environ.getPosix(init.environ, "DDSZ_NO_MULTICAST") != null;
    const participant_id: ?u16 = if (std.process.Environ.getPosix(init.environ, "DDSZ_PARTICIPANT_ID")) |text|
        std.fmt.parseInt(u16, text, 10) catch null
    else
        null;
    var peer_buf: [2]ddsz.transport.Address = undefined;
    var peer_count: usize = 0;
    const parsePeer = struct {
        fn run(text: []const u8, tcp: bool) ?ddsz.transport.Address {
            var endpoint = text;
            var logical: u16 = 0;
            if (tcp) {
                if (std.mem.indexOfScalar(u8, text, '/')) |slash| {
                    endpoint = text[0..slash];
                    logical = std.fmt.parseInt(u16, text[slash + 1 ..], 10) catch 0;
                }
            }
            const colon = std.mem.lastIndexOfScalar(u8, endpoint, ':') orelse return null;
            const host = endpoint[0..colon];
            const port = std.fmt.parseInt(u16, endpoint[colon + 1 ..], 10) catch 0;
            if (port == 0) return null;
            if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
                const parsed = std.Io.net.Ip6Address.parse(host[1 .. host.len - 1], 0) catch return null;
                var addr = if (tcp)
                    ddsz.transport.Address.tcpV6(parsed.bytes, port, 0)
                else
                    ddsz.transport.Address.v6(parsed.bytes, port, 0);
                addr.logical_port = logical;
                return addr;
            }
            var ip: [4]u8 = .{ 127, 0, 0, 1 };
            var it = std.mem.splitScalar(u8, host, '.');
            var i: usize = 0;
            while (it.next()) |part| : (i += 1) {
                if (i >= 4) break;
                ip[i] = std.fmt.parseInt(u8, part, 10) catch 0;
            }
            var addr = if (tcp)
                ddsz.transport.Address.tcpV4(ip, port)
            else
                ddsz.transport.Address.v4(ip, port);
            addr.logical_port = logical;
            return addr;
        }
    }.run;
    // Discovery server entries accept the FastDDS TCP syntax
    // `TCPv4:[address]:port` in addition to plain UDP `address:port`.
    const parseDiscoveryServer = struct {
        fn run(entry: []const u8) ?ddsz.transport.Address {
            if (std.mem.startsWith(u8, entry, "TCPv4:[")) {
                const rest = entry["TCPv4:[".len..];
                const close = std.mem.indexOfScalar(u8, rest, ']') orelse return null;
                const host = rest[0..close];
                if (rest.len <= close + 1 or rest[close + 1] != ':') return null;
                const port = std.fmt.parseInt(u16, rest[close + 2 ..], 10) catch return null;
                if (port == 0) return null;
                var ip: [4]u8 = .{ 127, 0, 0, 1 };
                var it = std.mem.splitScalar(u8, host, '.');
                var i: usize = 0;
                while (it.next()) |part| : (i += 1) {
                    if (i >= 4) break;
                    ip[i] = std.fmt.parseInt(u8, part, 10) catch return null;
                }
                var addr = ddsz.transport.Address.tcpV4(ip, port);
                // FastDDS encodes a TCP server locator with the same value in
                // the physical and logical port fields.
                addr.logical_port = port;
                return addr;
            }
            return parsePeer(entry, false);
        }
    }.run;
    if (std.process.Environ.getPosix(init.environ, "DDSZ_TCP_PEER")) |text| {
        if (parsePeer(text, true)) |peer| {
            peer_buf[peer_count] = peer;
            peer_count += 1;
        }
    }
    if (std.process.Environ.getPosix(init.environ, "DDSZ_UDP_PEER")) |text| {
        if (parsePeer(text, false)) |peer| {
            peer_buf[peer_count] = peer;
            peer_count += 1;
        }
    }
    const initial_peers = peer_buf[0..peer_count];

    // Optional FastDDS Discovery Server client mode. The value follows
    // FastDDS's ROS_DISCOVERY_SERVER syntax: semicolon-separated `ip:port`
    // entries whose position is the server id (and therefore its default
    // GUID prefix). Empty entries keep their position but add no address.
    var discovery_server_buf: [8]ddsz.transport.Address = undefined;
    var discovery_server_prefix_buf: [8]ddsz.rtps.types.GuidPrefix = undefined;
    var discovery_server_count: usize = 0;
    if (std.process.Environ.getPosix(init.environ, "DDSZ_DISCOVERY_SERVER")) |text| {
        var it = std.mem.splitScalar(u8, text, ';');
        var server_id: usize = 0;
        while (it.next()) |entry| : (server_id += 1) {
            if (entry.len == 0) continue;
            if (discovery_server_count == discovery_server_buf.len) break;
            const server = parseDiscoveryServer(entry) orelse continue;
            discovery_server_buf[discovery_server_count] = server;
            discovery_server_prefix_buf[discovery_server_count] =
                ddsz.dds.participant.discoveryServerPrefixForId(@intCast(server_id));
            discovery_server_count += 1;
        }
    }
    const discovery_servers = discovery_server_buf[0..discovery_server_count];
    const discovery_server_prefixes = discovery_server_prefix_buf[0..discovery_server_count];

    // Optional Discovery Server server mode.
    const discovery_server_mode = std.process.Environ.getPosix(init.environ, "DDSZ_DISCOVERY_SERVER_MODE") != null or
        std.mem.eql(u8, mode, "discovery-server");
    const discovery_server_id: u8 = if (std.process.Environ.getPosix(init.environ, "DDSZ_DS_ID")) |text|
        std.fmt.parseInt(u8, text, 10) catch 0
    else
        0;
    const discovery_server_guid_prefix: ?ddsz.rtps.types.GuidPrefix = if (discovery_server_mode)
        ddsz.dds.participant.discoveryServerPrefixForId(discovery_server_id)
    else
        null;
    const discovery_server_port: ?u16 = if (std.process.Environ.getPosix(init.environ, "DDSZ_DS_PORT")) |text|
        std.fmt.parseInt(u16, text, 10) catch 11811
    else
        null;
    const discovery_server_backup = std.process.Environ.getPosix(init.environ, "DDSZ_DS_BACKUP") orelse "";
    // FastDDS SUPER_CLIENT: receive the server's whole discovery database.
    const discovery_server_super_client = std.process.Environ.getPosix(init.environ, "DDSZ_DS_SUPER_CLIENT") != null;

    // Optional Discovery Server peering. The value follows the same
    // semicolon-separated list syntax as ROS_DISCOVERY_SERVER: positions are
    // server ids and the entry for this server's own id is skipped.
    var ds_peer_buf: [8]ddsz.transport.Address = undefined;
    var ds_peer_prefix_buf: [8]ddsz.rtps.types.GuidPrefix = undefined;
    var ds_peer_count: usize = 0;
    if (std.process.Environ.getPosix(init.environ, "DDSZ_DS_PEERS")) |text| {
        var it = std.mem.splitScalar(u8, text, ';');
        var server_id: usize = 0;
        while (it.next()) |entry| : (server_id += 1) {
            if (server_id == discovery_server_id) continue;
            if (entry.len == 0) continue;
            if (ds_peer_count == ds_peer_buf.len) break;
            const peer = parseDiscoveryServer(entry) orelse continue;
            ds_peer_buf[ds_peer_count] = peer;
            ds_peer_prefix_buf[ds_peer_count] =
                ddsz.dds.participant.discoveryServerPrefixForId(@intCast(server_id));
            ds_peer_count += 1;
        }
    }
    const discovery_server_peers = ds_peer_buf[0..ds_peer_count];
    const discovery_server_peer_prefixes = ds_peer_prefix_buf[0..ds_peer_count];

    // Optional DDS-Security identity from base64 DER environment variables.
    var security: ?ddsz.dds.security_participant.Config = null;
    const sec_cert = decodeB64Env(init, allocator, "DDSZ_SEC_CERT_B64") catch null;
    const sec_key = decodeB64Env(init, allocator, "DDSZ_SEC_KEY_B64") catch null;
    const sec_ca = decodeB64Env(init, allocator, "DDSZ_SEC_CA_B64") catch null;
    const sec_perm_ca = decodeB64Env(init, allocator, "DDSZ_SEC_PERMISSIONS_CA_B64") catch null;
    if (sec_cert != null and sec_key != null and sec_ca != null) {
        var governance_xml: []const u8 = "";
        if (std.process.Environ.getPosix(init.environ, "DDSZ_SEC_GOVERNANCE")) |path| {
            governance_xml = readFile(allocator, path) catch "";
        }
        var permissions_document: []const u8 = "";
        if (std.process.Environ.getPosix(init.environ, "DDSZ_SEC_PERMISSIONS")) |path| {
            permissions_document = readFile(allocator, path) catch "";
        }
        security = .{
            .certificate_der = sec_cert.?,
            .private_key_der = sec_key.?,
            .ca_der = sec_ca.?,
            .trusted_ca_der = sec_ca.?,
            .permissions_ca_der = if (sec_perm_ca) |der| der else "",
            .governance_xml = governance_xml,
            .permissions = permissions_document,
        };
    }

    var participant = try ddsz.Participant.init(allocator, .{
        .domain_id = domain,
        .domain_tag = std.process.Environ.getPosix(init.environ, "DDSZ_DOMAIN_TAG") orelse "",
        .name = "ddsz-tool",
        .announce_interval_ms = 1000,
        .lease_duration_ms = 5000,
        .debug_packets = std.process.Environ.getPosix(init.environ, "DDSZ_DEBUG") != null,
        .interface_ip = interface_ip,
        .interface_ip_v6 = if (use_ipv6) ipv6_addr else null,
        .multicast_v6 = multicast_v6,
        .tcp_port = tcp_port,
        .tcp_only = tcp_only,
        .tcp_dialect = tcp_dialect,
        .tcp_tls = tcp_tls,
        .initial_peers = initial_peers,
        .discovery_servers = discovery_servers,
        .discovery_server_prefixes = discovery_server_prefixes,
        .discovery_server_super_client = discovery_server_super_client,
        .discovery_server_mode = discovery_server_mode,
        .discovery_server_backup_path = discovery_server_backup,
        .discovery_server_peers = discovery_server_peers,
        .discovery_server_peer_prefixes = discovery_server_peer_prefixes,
        .guid_prefix = discovery_server_guid_prefix,
        .metatraffic_port = discovery_server_port,
        .participant_id = participant_id,
        .multicast = !no_multicast,
        .security = security,
    });
    defer participant.deinit();

    std.debug.print("ddsz participant {f} id={d} domain={d} local={any}", .{
        participant.guid_prefix,
        participant.participant_id,
        domain,
        participant.local_ip,
    });
    if (participant.tcp) |*tcp| std.debug.print(" tcp={d}", .{tcp.listen_port});
    std.debug.print("\n", .{});

    if (std.mem.eql(u8, mode, "discovery-server")) {
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(50);
        }
        std.debug.print("discovery server stopped\n", .{});
        return;
    }

    if (std.mem.eql(u8, mode, "publish-dynamic")) {
        const DynSample = struct { seq: u32, key: u32 };
        var writer = try ddsz.TypedWriter(DynSample).init(&participant, "ddsz/dyn", "DynSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(.{ .seq = seq, .key = 0 });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("dyn pub wrote={d} matched={d}\n", .{ seq, writer.matchedCount() });
        if (std.process.Environ.getPosix(init.environ, "DDSZ_PRINT_ENDPOINTS") != null) {
            const infos = try participant.snapshotEndpoints(allocator);
            defer ddsz.Participant.freeEndpointSnapshot(allocator, infos);
            for (infos) |info| {
                if (info.content_filter.filter_expression.len == 0) continue;
                std.debug.print("filter class={s} related=\"{s}\" expr=\"{s}\" params={d}\n", .{
                    info.content_filter.filter_class_name,
                    info.content_filter.related_topic_name,
                    info.content_filter.filter_expression,
                    info.content_filter.parameters.len,
                });
            }
        }
        return;
    }

    if (std.mem.eql(u8, mode, "publish-sample")) {
        const xcdr2 = std.process.Environ.getPosix(init.environ, "DDSZ_XCDR2") != null;
        const reliable = std.process.Environ.getPosix(init.environ, "DDSZ_RELIABLE") != null;
        var writer = try ddsz.TypedWriter(InteropSample).init(&participant, "ddsz/interop", "DdszSample", .{
            .qos = .{
                .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
                .history = if (reliable) .{ .kind = .keep_last, .depth = 1024 } else .{},
                .data_representation = if (xcdr2) 2 else 0,
                .disable_positive_acks = std.process.Environ.getPosix(init.environ, "DDSZ_DISABLE_POSITIVE_ACKS") != null,
                .transport_priority = if (std.process.Environ.getPosix(init.environ, "DDSZ_TRANSPORT_PRIORITY")) |text|
                    std.fmt.parseInt(i32, text, 10) catch 0
                else
                    0,
                .topic_data = std.process.Environ.getPosix(init.environ, "DDSZ_TOPIC_DATA") orelse "",
            },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        var last_report: i64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            const now = ddsz.rtps.types.monotonicNanos();
            if (now - last_report > std.time.ns_per_s) {
                last_report = now;
                std.debug.print("matched readers={d} seq={d}\n", .{ writer.matchedCount(), seq });
                if (std.process.Environ.getPosix(init.environ, "DDSZ_PRINT_ENDPOINTS") != null) {
                    if (participant.snapshotParticipants(allocator)) |peers| {
                        defer allocator.free(peers);
                        for (peers) |peer| {
                            if (participant.copyParticipantProperties(allocator, peer.guid_prefix)) |maybe| {
                                if (maybe) |owned_const| {
                                    var owned = owned_const;
                                    defer owned.deinit(allocator);
                                    for (owned.properties[0..owned.property_count]) |entry| {
                                        std.debug.print("participant property {s}={s}\n", .{ entry.name, entry.value });
                                    }
                                }
                            } else |_| {}
                        }
                    } else |_| {}
                    if (participant.snapshotEndpoints(allocator)) |infos| {
                        defer {
                            for (infos) |info| ddsz.Participant.freeEndpointInfo(allocator, info);
                            allocator.free(infos);
                        }
                        for (infos) |info| {
                            std.debug.print("endpoint kind={s} topic=\"{s}\" disable_positive_acks={} type_max_size={d}\n", .{
                                @tagName(info.kind),
                                info.topic_name,
                                info.disable_positive_acks,
                                info.type_max_size,
                            });
                            for (info.properties.properties[0..info.properties.property_count]) |entry| {
                                std.debug.print("  property {s}={s}\n", .{ entry.name, entry.value });
                            }
                            if (info.content_filter.filter_expression.len != 0) {
                                std.debug.print("  filter class={s} related=\"{s}\" expr=\"{s}\" params={d}\n", .{
                                    info.content_filter.filter_class_name,
                                    info.content_filter.related_topic_name,
                                    info.content_filter.filter_expression,
                                    info.content_filter.parameters.len,
                                });
                            }
                        }
                    } else |_| {}
                }
            }
            try writer.write(.{ .seq = seq, .key = 0, .baggage = .{ 1, 2, 3, 4, 5, 6, 7, 8 } });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("done seq={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-keyed-sample")) {
        const reliable = std.process.Environ.getPosix(init.environ, "DDSZ_RELIABLE") != null;
        var writer = try ddsz.KeyedWriter(KeyedInteropSample, &.{"id"}).init(
            &participant,
            "ddsz/keyed",
            "KeyedSample",
            .{
                .qos = .{
                    .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
                    .history = .{ .kind = .keep_last, .depth = 1024 },
                },
            },
        );
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        var last_report: i64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            const now = ddsz.rtps.types.monotonicNanos();
            if (now - last_report > std.time.ns_per_s) {
                last_report = now;
                std.debug.print("matched readers={d} seq={d}\n", .{ writer.matchedCount(), seq });
            }
            for (1..4) |id| {
                try writer.writeKeyed(.{ .id = @intCast(id), .seq = seq });
                seq +%= 1;
            }
            ddsz.transport.sleepMs(10);
        }
        for (1..4) |id| {
            const handle = try writer.keyHash(.{ .id = @intCast(id), .seq = 0 });
            std.debug.print("KEYED_HANDLE id={d} handle=", .{id});
            for (handle) |byte| std.debug.print("{x:0>2}", .{byte});
            std.debug.print("\n", .{});
        }
        try writer.dispose(.{ .id = 1, .seq = 0 });
        try writer.unregister(.{ .id = 2, .seq = 0 });
        if (reliable) _ = try writer.waitForAcknowledgments(500);
        // Stay alive briefly after the control samples. Exiting immediately
        // lets peers collapse the instances to NOT_ALIVE_NO_WRITERS before
        // they take the dispose, which hides the DISPOSED state.
        const drain_until = ddsz.rtps.types.monotonicNanos() + 300 * std.time.ns_per_ms;
        while (ddsz.rtps.types.monotonicNanos() < drain_until) {
            try participant.step(5);
        }
        std.debug.print("KEYED_PUB wrote={d} disposed=1 unregistered=2 matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-bitset")) {
        const reliable = std.process.Environ.getPosix(init.environ, "DDSZ_RELIABLE") != null;
        var writer = try ddsz.TypedWriter(InteropBitsetSample).init(&participant, "ddsz/bitset", "BitsetSample", .{
            .qos = .{
                .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
                .history = if (reliable) .{ .kind = .keep_last, .depth = 1024 } else .{},
            },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        var last_report: i64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            const now = ddsz.rtps.types.monotonicNanos();
            if (now - last_report > std.time.ns_per_s) {
                last_report = now;
                std.debug.print("bitset pub matched readers={d} seq={d}\n", .{ writer.matchedCount(), seq });
            }
            try writer.write(.{ .seq = seq, .flags = bitsetForSeq(seq) });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("bitset pub done seq={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-bitset")) {
        const reliable = std.process.Environ.getPosix(init.environ, "DDSZ_RELIABLE") != null;
        var reader = try ddsz.TypedReader(InteropBitsetSample).init(&participant, "ddsz/bitset", "BitsetSample", .{
            .qos = .{
                .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
                .history = if (reliable) .{ .kind = .keep_last, .depth = 1024 } else .{},
            },
        });
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var last_seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var sample: InteropBitsetSample = undefined;
            while (try reader.take(&sample)) {
                count += 1;
                last_seq = sample.seq;
                if (!bitsetMatches(sample.seq, sample.flags)) wrong += 1;
            }
        }
        std.debug.print("bitset received={d} wrong={d} last_seq={d} matched_writers={d}\n", .{
            count, wrong, last_seq, reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-bitset-short")) {
        var reader = try ddsz.TypedReader(InteropBitsetShortSample).init(&participant, "ddsz/bitset", "BitsetShort", .{});
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var last_seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var sample: InteropBitsetShortSample = undefined;
            while (try reader.take(&sample)) {
                count += 1;
                last_seq = sample.seq;
                if (sample.flags.a != @as(i8, @intCast(sample.seq & 0x7)) or
                    sample.flags.b != ((sample.seq & 0x8) != 0))
                {
                    wrong += 1;
                }
            }
        }
        std.debug.print("bitset short received={d} wrong={d} last_seq={d} matched_writers={d}\n", .{
            count, wrong, last_seq, reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-oracle")) {
        // Same member layout and type name as the CycloneDDS idlc oracle used
        // by the XTypes type discovery tests.
        const OracleSample = struct { key: u32, seq: u32, baggage: [8]u8 };
        const topic_name = std.process.Environ.getPosix(init.environ, "DDSZ_TOPIC") orelse "ddsz/interop";
        const type_name = std.process.Environ.getPosix(init.environ, "DDSZ_TYPE") orelse "oracle::OracleSample";
        const reliable = std.process.Environ.getPosix(init.environ, "DDSZ_RELIABLE") != null;
        var writer = try ddsz.KeyedWriter(OracleSample, &.{"key"}).init(&participant, topic_name, type_name, .{
            .qos = .{ .reliability = .{ .kind = if (reliable) .reliable else .best_effort } },
        });
        defer writer.deinit();
        // Wait for the reader before writing: volatile reliable history is
        // depth 1, so a sample written before matching would occupy the only
        // history slot and block the writer forever.
        const match_deadline = ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
        while (writer.matchedCount() == 0 and ddsz.rtps.types.monotonicNanos() < match_deadline) {
            try participant.step(5);
        }
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        var last_report: i64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            const now = ddsz.rtps.types.monotonicNanos();
            if (now - last_report > std.time.ns_per_s) {
                last_report = now;
                std.debug.print("oracle matched readers={d} seq={d}\n", .{ writer.matchedCount(), seq });
            }
            try writer.writeKeyed(.{ .key = 1, .seq = seq, .baggage = .{ 1, 2, 3, 4, 5, 6, 7, 8 } });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("oracle done seq={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-enum")) {
        const Color = enum(u32) { RED, GREEN, BLUE };
        const EnumSample = struct { id: u32, color: Color };
        var writer = try ddsz.KeyedWriter(EnumSample, &.{"id"}).init(&participant, "ddsz/enum", "oracle::EnumSample", .{
            .qos = .{ .reliability = .{ .kind = .reliable } },
        });
        defer writer.deinit();
        const match_deadline = ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
        while (writer.matchedCount() == 0 and ddsz.rtps.types.monotonicNanos() < match_deadline) {
            try participant.step(5);
        }
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.writeKeyed(.{ .id = seq + 1, .color = switch (seq % 3) {
                0 => .RED,
                1 => .GREEN,
                else => .BLUE,
            } });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("enum pub sent={d} matched={d} known_types={d} resolved={d}\n", .{
            seq, writer.matchedCount(), participant.knownTypeCount(), participant.resolvedTypeCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-enum-prefix")) {
        // Appendable writer enum with RED/GREEN/BLUE. The reader's appendable
        // enum only knows RED/GREEN and uses a different type name, so matching
        // requires recursive enum assignability.
        var writer = try ddsz.TypedWriter(InteropEnumSample).init(&participant, "ddsz/enum", "oracle::AppendableEnumSample", .{
            .qos = .{ .reliability = .{ .kind = .reliable } },
        });
        defer writer.deinit();
        const match_deadline = ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
        while (writer.matchedCount() == 0 and ddsz.rtps.types.monotonicNanos() < match_deadline) {
            try participant.step(5);
        }
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(.{
                .id = seq + 1,
                .color = .{ .value = if (seq % 2 == 0) .RED else .GREEN },
            });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("enum prefix pub sent={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-enum-short")) {
        var reader = try ddsz.TypedReader(InteropShortEnumSample).init(&participant, "ddsz/enum", "oracle::AppendableShortEnumSample", .{
            .qos = .{ .reliability = .{ .kind = .reliable } },
        });
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var last_id: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var sample: InteropShortEnumSample = undefined;
            while (try reader.take(&sample)) {
                count += 1;
                last_id = sample.id;
                const expected: InteropShortColor = if ((sample.id - 1) % 2 == 0) .RED else .GREEN;
                if (sample.color.value != expected) wrong += 1;
            }
        }
        std.debug.print("enum short received={d} wrong={d} last_id={d} matched_writers={d}\n", .{
            count, wrong, last_id, reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-nested")) {
        const NestedInner = struct { a: i32, b: u32 };
        const NestedSample = struct { id: u32, inner: NestedInner, pair: [2]NestedInner };
        var writer = try ddsz.KeyedWriter(NestedSample, &.{"id"}).init(&participant, "ddsz/nested", "oracle::NestedSample", .{
            .qos = .{ .reliability = .{ .kind = .reliable } },
        });
        defer writer.deinit();
        const match_deadline = ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
        while (writer.matchedCount() == 0 and ddsz.rtps.types.monotonicNanos() < match_deadline) {
            try participant.step(5);
        }
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.writeKeyed(.{
                .id = seq + 1,
                .inner = .{ .a = @intCast(seq), .b = seq * 2 },
                .pair = .{ .{ .a = 1, .b = 2 }, .{ .a = 3, .b = 4 } },
            });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("nested pub sent={d} matched={d} known_types={d} resolved={d}\n", .{
            seq, writer.matchedCount(), participant.knownTypeCount(), participant.resolvedTypeCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-bounded")) {
        // Bounded string member: the peer's `string<10>` has a different
        // minimal hash but is assignable under the default
        // TypeConsistencyEnforcement policy (ignore_string_bounds = true).
        const BoundedSample = struct { key: u32, name: ddsz.cdr.Str };
        var writer = try ddsz.KeyedWriter(BoundedSample, &.{"key"}).init(&participant, "ddsz/bounded", "oracle::BoundedSample", .{
            .qos = .{ .reliability = .{ .kind = .reliable } },
        });
        defer writer.deinit();
        const match_deadline = ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
        while (writer.matchedCount() == 0 and ddsz.rtps.types.monotonicNanos() < match_deadline) {
            try participant.step(5);
        }
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.writeKeyed(.{ .key = seq + 1, .name = .{ .value = "abc" } });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("bounded pub sent={d} matched={d} known_types={d} resolved={d}\n", .{
            seq, writer.matchedCount(), participant.knownTypeCount(), participant.resolvedTypeCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-bounded-flat")) {
        // Unbounded writer string against a peer's `string<10>`. Under the
        // default TypeConsistencyEnforcement policy (ignore_string_bounds)
        // the types are assignable; a strict policy rejects them.
        const BoundedFlat = struct { key: u32, name: ddsz.cdr.Str };
        var writer = try ddsz.TypedWriter(BoundedFlat).init(&participant, "ddsz/bounded", "BoundedSample", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 8 },
            },
        });
        defer writer.deinit();
        const match_deadline = ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
        while (writer.matchedCount() == 0 and ddsz.rtps.types.monotonicNanos() < match_deadline) {
            try participant.step(5);
        }
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(.{ .key = seq, .name = .{ .value = "abc" } });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("bounded-flat pub sent={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-bounded-flat") or
        std.mem.eql(u8, mode, "subscribe-bounded-diff"))
    {
        const consistency_text = std.process.Environ.getPosix(init.environ, "DDSZ_TYPE_CONSISTENCY") orelse "allow";
        const strict_bounds = std.process.Environ.getPosix(init.environ, "DDSZ_STRICT_BOUNDS") != null;
        var consistency = ddsz.dds.qos.TypeConsistency{};
        if (std.ascii.eqlIgnoreCase(consistency_text, "disallow")) {
            consistency.kind = .disallow_type_coercion;
        }
        if (strict_bounds) {
            consistency.ignore_string_bounds = false;
            consistency.ignore_sequence_bounds = false;
        }
        const Runner = struct {
            fn run(
                comptime Sample: type,
                part: *ddsz.Participant,
                seconds_to_run: u64,
                tc: ddsz.dds.qos.TypeConsistency,
            ) !void {
                var reader = try ddsz.TypedReader(Sample).init(part, "ddsz/bounded", "BoundedSample", .{
                    .qos = .{
                        .reliability = .{ .kind = .reliable },
                        .history = .{ .kind = .keep_last, .depth = 8 },
                        .type_consistency = tc,
                        .resource_limits = .{ .max_samples = 64, .max_instances = 1, .max_samples_per_instance = 64 },
                    },
                });
                const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds_to_run)) * std.time.ns_per_s;
                var count: u64 = 0;
                var last: u32 = 0;
                while (ddsz.rtps.types.monotonicNanos() < deadline) {
                    try part.step(5);
                    var sample: Sample = undefined;
                    while (try reader.take(&sample)) {
                        count += 1;
                        last = sample.key;
                    }
                }
                std.debug.print("bounded-flat sub received={d} last={d} matched_writers={d}\n", .{ count, last, reader.matchedCount() });
            }
        };
        if (std.mem.eql(u8, mode, "subscribe-bounded-flat")) {
            const Sample = struct { key: u32, name: ddsz.cdr.Str };
            try Runner.run(Sample, &participant, seconds, consistency);
        } else {
            const Sample = struct { key: u32, label: ddsz.cdr.Str };
            try Runner.run(Sample, &participant, seconds, consistency);
        }
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-oracle")) {
        const OracleSample = struct { key: u32, seq: u32, baggage: [8]u8 };
        const topic_name = std.process.Environ.getPosix(init.environ, "DDSZ_TOPIC") orelse "ddsz/interop";
        const type_name = std.process.Environ.getPosix(init.environ, "DDSZ_TYPE") orelse "oracle::OracleSample";
        var reader = try ddsz.TypedReader(OracleSample).init(&participant, topic_name, type_name, .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var last_seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var sample: OracleSample = undefined;
            while (try reader.take(&sample)) {
                count += 1;
                last_seq = sample.seq;
            }
        }
        std.debug.print("oracle sub received={d} last_seq={d} matched={d} known_types={d} resolved={d}\n", .{
            count, last_seq, reader.matchedCount(), participant.knownTypeCount(), participant.resolvedTypeCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-union")) {
        var writer = try ddsz.TypedWriter(InteropUnion).init(&participant, "ddsz/union", "oracle::UnionSample", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 64 },
                .resource_limits = .{ .max_samples = 256, .max_instances = 1, .max_samples_per_instance = 256 },
            },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(.{ .num = seq });
            seq +%= 1;
            ddsz.transport.sleepMs(100);
        }
        std.debug.print("union pub wrote={d} matched={d} known_types={d} resolved={d}\n", .{
            seq, writer.matchedCount(), participant.knownTypeCount(), participant.resolvedTypeCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-union")) {
        var reader = try ddsz.TypedReader(InteropUnion).init(&participant, "ddsz/union", "oracle::UnionSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var last: u32 = 0;
        var wrong_variant: u64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            while (try reader.takeAlloc(allocator)) |value| {
                defer cdr.freeDecoded(InteropUnion, &value, allocator);
                switch (value) {
                    .num => |n| {
                        count += 1;
                        last = n;
                    },
                    else => wrong_variant += 1,
                }
            }
        }
        std.debug.print("union sub received={d} last={d} wrong={d} matched={d} known_types={d} resolved={d}\n", .{
            count, last, wrong_variant, reader.matchedCount(), participant.knownTypeCount(), participant.resolvedTypeCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-ext-union")) {
        var writer = try ddsz.TypedWriter(ExtUnionSample).init(&participant, "ddsz/interop_ext_union", "ddsz::interop::ExtUnionSample", .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .data_representation = 2,
            },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            const sample = if (seq % 2 == 0)
                ExtUnionSample{
                    .seq = seq,
                    .f = .{ .discriminator = 1, .payload = .{ .one = @intCast(seq) } },
                    .a = .{ .discriminator = 1, .payload = .{ .one = @intCast(seq + 1) } },
                }
            else
                ExtUnionSample{
                    .seq = seq,
                    .f = .{ .discriminator = 99, .payload = .{ .other = @as(f64, @floatFromInt(seq)) * 0.5 } },
                    .a = .{ .discriminator = 99, .payload = .{ .other = .{ .value = "x" } } },
                };
            try writer.write(sample);
            seq +%= 1;
            ddsz.transport.sleepMs(100);
        }
        std.debug.print("ext-union pub wrote={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-ext-union")) {
        var reader = try ddsz.TypedReader(ExtUnionSample).init(&participant, "ddsz/interop_ext_union", "ddsz::interop::ExtUnionSample", .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .data_representation = 2,
            },
        });
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var last: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            while (try reader.takeAlloc(allocator)) |value| {
                defer cdr.freeDecoded(ExtUnionSample, &value, allocator);
                if (value.seq % 2 == 0) {
                    if (value.f.discriminator == 1 and value.f.payload.one == @as(i32, @intCast(value.seq)) and
                        value.a.discriminator == 1 and value.a.payload.one == @as(i32, @intCast(value.seq + 1)))
                    {
                        count += 1;
                    } else {
                        wrong += 1;
                    }
                } else {
                    const expected = @as(f64, @floatFromInt(value.seq)) * 0.5;
                    if (value.f.discriminator == 99 and value.f.payload.other == expected and
                        value.a.discriminator == 99 and std.mem.eql(u8, value.a.payload.other.value, "x"))
                    {
                        count += 1;
                    } else {
                        wrong += 1;
                    }
                }
                last = value.seq;
            }
        }
        std.debug.print("ext-union sub received={d} wrong={d} last={d} matched={d}\n", .{
            count, wrong, last, reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-ros2-imu")) {
        const Imu = ros2_imu.sensor_msgs.msg.Imu;
        const ros2_topic = std.process.Environ.getPosix(init.environ, "DDSZ_ROS2_TOPIC") orelse "ddsz/ros2_imu";
        var writer = try ddsz.TypedWriter(Imu).init(
            &participant,
            ros2_topic,
            ros2_imu.sensor_msgs.msg.ImuTypeName,
            .{ .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 32 },
            } },
        );
        defer writer.deinit();
        const sample = Imu{
            .header = .{
                .stamp = .{ .sec = 1234, .nanosec = 5678 },
                .frame_id = .{ .value = "imu_link" },
            },
            .orientation = .{ .x = 0.1, .y = 0.2, .z = 0.3, .w = 0.9 },
            .orientation_covariance = .{ .value = .{
                1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5, 9.5,
            } },
            .angular_velocity = .{ .x = 0.01, .y = 0.02, .z = 0.03 },
            .angular_velocity_covariance = .{ .value = .{
                10.5, 11.5, 12.5, 13.5, 14.5, 15.5, 16.5, 17.5, 18.5,
            } },
            .linear_acceleration = .{ .x = 1.1, .y = 2.2, .z = 3.3 },
            .linear_acceleration_covariance = .{ .value = .{
                20.5, 21.5, 22.5, 23.5, 24.5, 25.5, 26.5, 27.5, 28.5,
            } },
        };
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(sample);
            count += 1;
            ddsz.transport.sleepMs(100);
        }
        std.debug.print("ros2-imu pub wrote={d} matched={d}\n", .{ count, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-ros2-imu")) {
        const Imu = ros2_imu.sensor_msgs.msg.Imu;
        const ros2_topic = std.process.Environ.getPosix(init.environ, "DDSZ_ROS2_TOPIC") orelse "ddsz/ros2_imu";
        var reader = try ddsz.TypedReader(Imu).init(
            &participant,
            ros2_topic,
            ros2_imu.sensor_msgs.msg.ImuTypeName,
            .{ .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 32 },
            } },
        );
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            while (try reader.takeAlloc(allocator)) |value| {
                defer cdr.freeDecoded(Imu, &value, allocator);
                var ok = value.header.stamp.sec == 1234 and value.header.stamp.nanosec == 5678 and
                    std.mem.eql(u8, value.header.frame_id.value, "imu_link") and
                    value.orientation.x == 0.1 and value.orientation.y == 0.2 and
                    value.orientation.z == 0.3 and value.orientation.w == 0.9 and
                    value.angular_velocity.x == 0.01 and value.angular_velocity.y == 0.02 and
                    value.angular_velocity.z == 0.03 and value.linear_acceleration.x == 1.1 and
                    value.linear_acceleration.y == 2.2 and value.linear_acceleration.z == 3.3;
                for (0..9) |i| {
                    const offset: f64 = @floatFromInt(i);
                    ok = ok and
                        value.orientation_covariance.value[i] == 1.5 + offset and
                        value.angular_velocity_covariance.value[i] == 10.5 + offset and
                        value.linear_acceleration_covariance.value[i] == 20.5 + offset;
                }
                if (ok) count += 1 else wrong += 1;
            }
        }
        std.debug.print("ros2-imu sub received={d} wrong={d} matched={d}\n", .{
            count, wrong, reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-evolved-v1")) {
        var writer = try ddsz.TypedWriter(EvolvedV1).init(&participant, "ddsz/evolved", "demo::Evolved", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 32 },
                .data_representation = 2,
            },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(.{ .value = .{ .first = 7 } });
            count += 1;
            ddsz.transport.sleepMs(100);
        }
        std.debug.print("evolved-v1 pub wrote={d} matched={d}\n", .{ count, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-evolved-v2")) {
        var writer = try ddsz.TypedWriter(EvolvedV2).init(&participant, "ddsz/evolved", "demo::Evolved", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 32 },
                .data_representation = 2,
            },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(.{ .value = .{ .first = 7, .second = 11 } });
            count += 1;
            ddsz.transport.sleepMs(100);
        }
        std.debug.print("evolved-v2 pub wrote={d} matched={d}\n", .{ count, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-evolved-v1")) {
        var reader = try ddsz.TypedReader(EvolvedV1).init(&participant, "ddsz/evolved", "demo::Evolved", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 32 },
                .data_representation = 2,
            },
        });
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            while (try reader.takeAlloc(allocator)) |value| {
                defer cdr.freeDecoded(EvolvedV1, &value, allocator);
                if (value.value.first == 7) count += 1 else wrong += 1;
            }
        }
        std.debug.print("evolved-v1 sub received={d} wrong={d} matched={d}\n", .{
            count, wrong, reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-evolved-v2")) {
        var reader = try ddsz.TypedReader(EvolvedV2).init(&participant, "ddsz/evolved", "demo::Evolved", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 32 },
                .data_representation = 2,
            },
        });
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var last_second: i32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            while (try reader.takeAlloc(allocator)) |value| {
                defer cdr.freeDecoded(EvolvedV2, &value, allocator);
                last_second = value.value.second;
                if (value.value.first == 7 and value.value.second == 9) count += 1 else wrong += 1;
            }
        }
        std.debug.print("evolved-v2 sub received={d} wrong={d} second={d} matched={d}\n", .{
            count, wrong, last_second, reader.matchedCount(),
        });
        return;
    }

    if (try autoid_peer.run(mode, &participant, allocator, seconds)) return;
    if (try collections_peer.run(mode, &participant, allocator, seconds)) return;
    if (try profile_peer.run(mode, &participant, allocator, seconds)) return;

    if (std.mem.eql(u8, mode, "publish-union-evolved")) {
        var writer = try ddsz.TypedWriter(InteropUnionFull).init(&participant, "ddsz/union", "oracle::FullUnion", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(.{ .num = seq });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("union evolved pub wrote={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-union-short")) {
        var reader = try ddsz.TypedReader(InteropUnionShort).init(&participant, "ddsz/union", "oracle::ShortUnion", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var last: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var sample: InteropUnionShort = undefined;
            while (try reader.take(&sample)) {
                switch (sample) {
                    .num => |n| {
                        count += 1;
                        last = n;
                    },
                    else => wrong += 1,
                }
            }
        }
        std.debug.print("union short received={d} wrong={d} last={d} matched_writers={d}\n", .{
            count, wrong, last, reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-map")) {
        var writer = try ddsz.TypedWriter(InteropMapSample).init(&participant, "ddsz/map", "MapSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        defer writer.deinit();
        var entries = [_]InteropAttrMap.Entry{
            .{ .key = .{ .value = "alpha" }, .value = 1 },
            .{ .key = .{ .value = "beta" }, .value = 2 },
        };
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(.{ .id = seq, .attrs = .{ .entries = &entries } });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("map pub wrote={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-map")) {
        var reader = try ddsz.TypedReader(InteropMapSample).init(&participant, "ddsz/map", "MapSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var last: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            while (try reader.takeAlloc(allocator)) |sample| {
                var value = sample;
                defer cdr.freeDecoded(InteropMapSample, &value, allocator);
                count += 1;
                last = value.id;
                if (value.attrs.entries.len != 2 or
                    !std.mem.eql(u8, value.attrs.entries[0].key.value, "alpha") or
                    value.attrs.entries[0].value != 1 or
                    !std.mem.eql(u8, value.attrs.entries[1].key.value, "beta") or
                    value.attrs.entries[1].value != 2)
                {
                    wrong += 1;
                }
            }
        }
        std.debug.print("map received={d} wrong={d} last={d} matched_writers={d}\n", .{
            count, wrong, last, reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-dynamic")) {
        const DynSample = struct { seq: u32, key: u32 };
        var reader = try ddsz.TypedReader(DynSample).init(&participant, "ddsz/dyn", "DynSample", .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var last_seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var sample: DynSample = undefined;
            while (try reader.take(&sample)) {
                count += 1;
                last_seq = sample.seq;
            }
        }
        std.debug.print("dynamic received={d} last_seq={d} matched_writers={d} known_types={d} resolved={d}\n", .{
            count, last_seq, reader.matchedCount(), participant.knownTypeCount(), participant.resolvedTypeCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-dynamic-runtime")) {
        var builder = ddsz.DynamicTypeBuilder.init(allocator);
        defer builder.deinit();
        const dyn_type = try builder.structType("DynSample", &.{
            .{ .name = "seq", .type = &ddsz.dds.dynamic_data.uint32_type },
            .{ .name = "key", .type = &ddsz.dds.dynamic_data.uint32_type },
        });
        var reader = try ddsz.DynamicReader.init(&participant, "ddsz/dyn", "DynSample", dyn_type, .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var last_seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            while (try reader.take(allocator)) |data_value| {
                var data = data_value;
                defer data.deinit();
                count += 1;
                last_seq = @intCast(data.field("seq").?.uint);
            }
        }
        std.debug.print("dynamic-runtime received={d} last_seq={d} matched_writers={d}\n", .{
            count, last_seq, reader.local.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-dynamic-runtime")) {
        var builder = ddsz.DynamicTypeBuilder.init(allocator);
        defer builder.deinit();
        const dyn_type = try builder.structType("DynSample", &.{
            .{ .name = "seq", .type = &ddsz.dds.dynamic_data.uint32_type },
            .{ .name = "key", .type = &ddsz.dds.dynamic_data.uint32_type },
        });
        var writer = try ddsz.DynamicWriter.init(&participant, "ddsz/dyn", "DynSample", dyn_type, .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            const values = [_]ddsz.DynamicValue{
                .{ .uint = seq },
                .{ .uint = 1 },
            };
            try writer.write(.{ .struct_value = &values });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("dynamic-runtime pub wrote={d} matched={d}\n", .{
            seq, writer.local.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-dynamic-cyclone")) {
        var builder = ddsz.DynamicTypeBuilder.init(allocator);
        defer builder.deinit();
        const baggage = try builder.arrayType(&ddsz.dds.dynamic_data.uint8_type, 8);
        const dyn_type = try builder.structType("DdszSample", &.{
            .{ .name = "seq", .type = &ddsz.dds.dynamic_data.uint32_type },
            .{ .name = "key", .type = &ddsz.dds.dynamic_data.uint32_type },
            .{ .name = "baggage", .type = baggage },
        });
        var reader = try ddsz.DynamicReader.init(&participant, "ddsz/interop", "DdszSample", dyn_type, .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .type_consistency = .{ .kind = .disallow_type_coercion },
            },
        });
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var last_seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            while (try reader.take(allocator)) |data_value| {
                var data = data_value;
                defer data.deinit();
                const bytes = data.field("baggage").?.array_value;
                var ok = bytes.len == 8;
                if (ok) {
                    for (bytes, 0..) |byte, index| {
                        if (byte.uint != index + 1) {
                            ok = false;
                            break;
                        }
                    }
                }
                if (!ok) {
                    wrong += 1;
                    continue;
                }
                count += 1;
                last_seq = @intCast(data.field("seq").?.uint);
            }
        }
        std.debug.print("dynamic-cyclone received={d} wrong={d} last_seq={d} matched_writers={d}\n", .{
            count, wrong, last_seq, reader.local.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-dynamic-cyclone")) {
        var builder = ddsz.DynamicTypeBuilder.init(allocator);
        defer builder.deinit();
        const baggage = try builder.arrayType(&ddsz.dds.dynamic_data.uint8_type, 8);
        const dyn_type = try builder.structType("DdszSample", &.{
            .{ .name = "seq", .type = &ddsz.dds.dynamic_data.uint32_type },
            .{ .name = "key", .type = &ddsz.dds.dynamic_data.uint32_type },
            .{ .name = "baggage", .type = baggage },
        });
        var writer = try ddsz.DynamicWriter.init(&participant, "ddsz/interop", "DdszSample", dyn_type, .{
            .qos = .{ .reliability = .{ .kind = .best_effort } },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        const baggage_values = [_]ddsz.DynamicValue{
            .{ .uint = 1 },
            .{ .uint = 2 },
            .{ .uint = 3 },
            .{ .uint = 4 },
            .{ .uint = 5 },
            .{ .uint = 6 },
            .{ .uint = 7 },
            .{ .uint = 8 },
        };
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            const values = [_]ddsz.DynamicValue{
                .{ .uint = seq },
                .{ .uint = 0 },
                .{ .array_value = &baggage_values },
            };
            try writer.write(.{ .struct_value = &values });
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("dynamic-cyclone pub wrote={d} matched={d}\n", .{
            seq, writer.local.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-appendable")) {
        var writer = try ddsz.TypedWriter(InteropAppendable).init(&participant, "ddsz/appendable", "oracle::AppendableSample", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 64 },
                .resource_limits = .{ .max_samples = 256, .max_instances = 1, .max_samples_per_instance = 256 },
                .data_representation = 2,
            },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(.{ .value = .{ .id = seq, .value = seq + 1 } });
            seq +%= 1;
            ddsz.transport.sleepMs(100);
        }
        std.debug.print("appendable pub wrote={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "dump-raw")) {
        const topic_name = std.process.Environ.getPosix(init.environ, "DDSZ_TOPIC") orelse "ddsz/appendable";
        const type_name = std.process.Environ.getPosix(init.environ, "DDSZ_TYPE") orelse "oracle::AppendableSample";
        const rep: u16 = if (std.process.Environ.getPosix(init.environ, "DDSZ_REP")) |v| (std.fmt.parseInt(u16, v, 10) catch 2) else 2;
        const reader = try participant.createReader(topic_name, type_name, .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .data_representation = rep,
            },
        });
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var dumped: usize = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            while (reader.take(allocator)) |sample| {
                defer allocator.free(sample.payload);
                if (dumped >= 3) continue;
                std.debug.print("raw payload bytes={d} ", .{sample.payload.len});
                for (sample.payload) |b| std.debug.print("{x:0>2}", .{b});
                std.debug.print("\n", .{});
                dumped += 1;
            }
        }
        std.debug.print("raw sub received_total_dumped={d} matched={d}\n", .{ dumped, reader.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-appendable")) {
        var reader = try ddsz.TypedReader(InteropAppendable).init(&participant, "ddsz/appendable", "oracle::AppendableSample", .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .data_representation = 2,
            },
        });
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var last_id: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var value: InteropAppendable = undefined;
            while (try reader.take(&value)) {
                if (value.value.value == value.value.id + 1) count += 1 else wrong += 1;
                last_id = value.value.id;
            }
        }
        std.debug.print("appendable sub received={d} wrong={d} last_id={d} matched={d}\n", .{
            count, wrong, last_id, reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-mutable")) {
        var writer = try ddsz.TypedWriter(InteropMutable).init(&participant, "ddsz/mutable", "oracle::MutableSample", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 64 },
                .resource_limits = .{ .max_samples = 256, .max_instances = 1, .max_samples_per_instance = 256 },
                .data_representation = 2,
            },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(.{ .value = .{ .id = seq, .value = seq + 1 } });
            seq +%= 1;
            ddsz.transport.sleepMs(100);
        }
        std.debug.print("mutable pub wrote={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-mutable")) {
        var reader = try ddsz.TypedReader(InteropMutable).init(&participant, "ddsz/mutable", "oracle::MutableSample", .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .data_representation = 2,
            },
        });
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var last_id: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var value: InteropMutable = undefined;
            while (try reader.take(&value)) {
                if (value.value.value == value.value.id + 1) count += 1 else wrong += 1;
                last_id = value.value.id;
            }
        }
        std.debug.print("mutable sub received={d} wrong={d} last_id={d} matched={d}\n", .{
            count, wrong, last_id, reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-optional")) {
        var writer = try ddsz.TypedWriter(InteropOptional).init(&participant, "ddsz/optional", "oracle::OptionalSample", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 64 },
                .resource_limits = .{ .max_samples = 256, .max_instances = 1, .max_samples_per_instance = 256 },
                .data_representation = 2,
            },
        });
        defer writer.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            try writer.write(.{ .maybe = if (seq % 2 == 0) 42 else null, .always = 7 });
            seq +%= 1;
            ddsz.transport.sleepMs(100);
        }
        std.debug.print("optional pub wrote={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-optional")) {
        var reader = try ddsz.TypedReader(InteropOptional).init(&participant, "ddsz/optional", "oracle::OptionalSample", .{
            .qos = .{
                .reliability = .{ .kind = .best_effort },
                .data_representation = 2,
            },
        });
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var present: u64 = 0;
        var absent: u64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var value: InteropOptional = undefined;
            while (try reader.take(&value)) {
                if (value.always == 7) count += 1 else wrong += 1;
                if (value.maybe) |v| {
                    if (v == 42) present += 1 else wrong += 1;
                } else {
                    absent += 1;
                }
            }
        }
        std.debug.print("optional sub received={d} wrong={d} present={d} absent={d} matched={d}\n", .{
            count, wrong, present, absent, reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-sample")) {
        const xcdr2 = std.process.Environ.getPosix(init.environ, "DDSZ_XCDR2") != null;
        const reliable = std.process.Environ.getPosix(init.environ, "DDSZ_RELIABLE") != null;
        const options = ddsz.dds.participant.ReaderOptions{
            .qos = .{
                .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
                .history = if (reliable) .{ .kind = .keep_last, .depth = 1024 } else .{},
                .data_representation = if (xcdr2) 2 else 0,
                .disable_positive_acks = std.process.Environ.getPosix(init.environ, "DDSZ_DISABLE_POSITIVE_ACKS") != null,
            },
        };
        const filter_expression = std.process.Environ.getPosix(init.environ, "DDSZ_CONTENT_FILTER");
        const filter_topic_name = std.process.Environ.getPosix(init.environ, "DDSZ_CONTENT_FILTER_TOPIC");
        var reader = blk: {
            if (filter_expression) |expression| {
                if (filter_topic_name) |cft_name| {
                    // Exercise the ContentFilteredTopic entity path: the
                    // reader is created on a TopicDescription rather than
                    // configured after creation.
                    const topic = try participant.createTopic("ddsz/interop", "DdszSample", .{});
                    const cft = try participant.createContentFilteredTopic(cft_name, topic, expression, &.{});
                    break :blk try ddsz.TypedReader(InteropSample).initOnContentFilteredTopic(&participant, cft, options);
                }
                break :blk try ddsz.TypedReader(InteropSample).initFiltered(&participant, "ddsz/interop", "DdszSample", options, expression);
            }
            break :blk try ddsz.TypedReader(InteropSample).init(&participant, "ddsz/interop", "DdszSample", options);
        };
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var wrong: u64 = 0;
        var last_seq: u32 = 0;
        var min_seq: u32 = std.math.maxInt(u32);
        const expected_baggage = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var sample: InteropSample = undefined;
            while (try reader.take(&sample)) {
                count += 1;
                last_seq = sample.seq;
                if (sample.seq < min_seq) min_seq = sample.seq;
                if (!std.mem.eql(u8, &sample.baggage, &expected_baggage)) wrong += 1;
            }
        }
        std.debug.print("received={d} wrong={d} last_seq={d} min_seq={d} matched_writers={d}\n", .{ count, wrong, last_seq, min_seq, reader.matchedCount() });
        if (std.process.Environ.getPosix(init.environ, "DDSZ_PRINT_ENDPOINTS") != null) {
            if (participant.snapshotEndpoints(allocator)) |infos| {
                defer {
                    for (infos) |info| ddsz.Participant.freeEndpointInfo(allocator, info);
                    allocator.free(infos);
                }
                for (infos) |info| {
                    std.debug.print("endpoint kind={s} topic=\"{s}\" disable_positive_acks={} type_max_size={d}\n", .{
                        @tagName(info.kind),
                        info.topic_name,
                        info.disable_positive_acks,
                        info.type_max_size,
                    });
                }
            } else |_| {}
        }
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-keyed-sample")) {
        const reliable = std.process.Environ.getPosix(init.environ, "DDSZ_RELIABLE") != null;
        var reader = try ddsz.TypedReader(KeyedInteropSample).initWithKeyFields(
            &participant,
            "ddsz/keyed",
            "KeyedSample",
            .{
                .qos = .{
                    .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
                    .history = .{ .kind = .keep_last, .depth = 1024 },
                },
            },
            &.{"id"},
        );
        defer reader.deinit();
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var disposed: u64 = 0;
        var unregistered: u64 = 0;
        var mismatched: u64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var sample: KeyedInteropSample = undefined;
            while (try reader.takeSample(&sample)) |info| {
                count += 1;
                switch (info.instance_state) {
                    .disposed => disposed += 1,
                    .unregistered => unregistered += 1,
                    .alive => {},
                }
                // Control samples carry only the key: decode the id from the
                // cached instance key. For alive samples compare the wire
                // handle (the peer's KeyHash) with our own computation.
                var display_id = sample.id;
                var computed: ?[16]u8 = null;
                if (info.instance_state == .alive) {
                    const handle = try reader.lookupInstance(sample);
                    computed = handle;
                    if (!std.mem.eql(u8, &handle, &info.instance_handle)) mismatched += 1;
                } else if (try reader.getKeyValue(info.instance_handle)) |key| {
                    display_id = key.id;
                } else {
                    // Taking the last sample of a dead instance purges it, so
                    // get_key_value is allowed to fail (FastDDS behaves the
                    // same). Recover the single uint32 key from the wire
                    // KeyHash: RTPS pads keys shorter than 16 bytes as-is.
                    display_id = std.mem.readInt(u32, info.instance_handle[0..4], .big);
                }
                std.debug.print("KEYED id={d} seq={d} state={s} handle=", .{
                    display_id,
                    sample.seq,
                    @tagName(info.instance_state),
                });
                for (info.instance_handle) |byte| std.debug.print("{x:0>2}", .{byte});
                if (computed) |handle| {
                    std.debug.print(" computed=", .{});
                    for (handle) |byte| std.debug.print("{x:0>2}", .{byte});
                }
                std.debug.print("\n", .{});
            }
        }
        std.debug.print(
            "KEYED_SUB received={d} disposed={d} unregistered={d} handle_mismatch={d} matched_writers={d}\n",
            .{ count, disposed, unregistered, mismatched, reader.matchedCount() },
        );
        return;
    }

    if (std.mem.eql(u8, mode, "publish-identity")) {
        // Publish one sample whose related sample identity is a fixed value,
        // used to verify DDS-RPC request/reply correlation on the wire.
        const reliable = std.process.Environ.getPosix(init.environ, "DDSZ_RELIABLE") != null;
        var writer = try ddsz.TypedWriter(InteropSample).init(&participant, "ddsz/interop", "DdszSample", .{
            .qos = .{
                .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
                .history = if (reliable) .{ .kind = .keep_last, .depth = 1024 } else .{},
            },
        });
        defer writer.deinit();
        const related = ddsz.SampleIdentity{
            .writer_guid = writer.local.guid,
            .sequence_number = ddsz.SequenceNumber.fromI64(42),
        };
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var sent = false;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            if (!sent and writer.matchedCount() > 0) {
                try writer.writeWithParams(.{ .seq = 1, .key = 0, .baggage = .{ 1, 2, 3, 4, 5, 6, 7, 8 } }, .{
                    .related_sample_identity = related,
                });
                sent = true;
            }
            ddsz.transport.sleepMs(5);
        }
        std.debug.print("identity published sent={} related_sn={d} related_guid={f} matched={d}\n", .{
            sent,
            related.sequence_number.toI64(),
            related.writer_guid,
            writer.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-identity")) {
        const reliable = std.process.Environ.getPosix(init.environ, "DDSZ_RELIABLE") != null;
        var reader = try ddsz.TypedReader(InteropSample).init(&participant, "ddsz/interop", "DdszSample", .{
            .qos = .{
                .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
                .history = if (reliable) .{ .kind = .keep_last, .depth = 1024 } else .{},
            },
        });
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var related_count: u64 = 0;
        var last_related_sn: i64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var sample: InteropSample = undefined;
            while (try reader.takeSample(&sample)) |info| {
                count += 1;
                if (!info.related_sample_identity.isUnknown()) {
                    related_count += 1;
                    last_related_sn = info.related_sample_identity.sequence_number.toI64();
                }
                std.debug.print("identity sample seq={d} sample_sn={d} related_sn={d} related_known={} related_guid={f}\n", .{
                    sample.seq,
                    info.sample_identity.sequence_number.toI64(),
                    info.related_sample_identity.sequence_number.toI64(),
                    !info.related_sample_identity.isUnknown(),
                    info.related_sample_identity.writer_guid,
                });
            }
        }
        std.debug.print("identity received={d} related={d} last_related_sn={d} matched_writers={d}\n", .{
            count,
            related_count,
            last_related_sn,
            reader.matchedCount(),
        });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-large")) {
        // 100 KiB payload: exercises DATA_FRAG/HEARTBEAT_FRAG/NACK_FRAG.
        const LargeSample = struct { seq: u32, baggage: [100_000]u8 };
        var writer = try ddsz.TypedWriter(LargeSample).init(&participant, "ddsz/large", "LargeSample", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 8 },
            },
        });
        defer writer.deinit();
        // Wait for the reader so the small reliable history is not filled
        // before discovery completes.
        const match_deadline = ddsz.rtps.types.monotonicNanos() + 5 * std.time.ns_per_s;
        while (writer.matchedCount() == 0 and ddsz.rtps.types.monotonicNanos() < match_deadline) {
            try participant.step(5);
        }
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        var last_report: i64 = 0;
        var sample: LargeSample = .{ .seq = 0, .baggage = undefined };
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            const now = ddsz.rtps.types.monotonicNanos();
            if (now - last_report > std.time.ns_per_s) {
                last_report = now;
                std.debug.print("large matched readers={d} seq={d}\n", .{ writer.matchedCount(), seq });
            }
            sample.seq = seq;
            @memset(sample.baggage[0..], @truncate(seq));
            try writer.write(sample);
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("large done seq={d} matched={d}\n", .{ seq, writer.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "subscribe-large")) {
        const LargeSample = struct { seq: u32, baggage: [100_000]u8 };
        var reader = try ddsz.TypedReader(LargeSample).init(&participant, "ddsz/large", "LargeSample", .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 8 },
                .resource_limits = .{ .max_samples = 32, .max_instances = 1, .max_samples_per_instance = 32 },
            },
        });
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var count: u64 = 0;
        var last_seq: u32 = 0;
        var wrong: u64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            var sample: LargeSample = undefined;
            while (try reader.take(&sample)) {
                count += 1;
                last_seq = sample.seq;
                // The ddsz publisher fills the payload with seq & 0xff; the
                // FastDDS fixture uses the byte offset (0, 1, ..., 0x9f).
                const fd_pattern = sample.baggage[0] == 0 and
                    sample.baggage[1] == 1 and
                    sample.baggage[99_999] == 0x9f;
                const own_pattern = sample.baggage[0] == @as(u8, @truncate(sample.seq)) and
                    sample.baggage[99_999] == @as(u8, @truncate(sample.seq));
                if (!fd_pattern and !own_pattern) wrong += 1;
            }
        }
        std.debug.print("large received={d} last_seq={d} wrong={d} matched_writers={d}\n", .{ count, last_seq, wrong, reader.matchedCount() });
        return;
    }

    if (std.mem.eql(u8, mode, "publish-keyedseq")) {
        const reliable = std.process.Environ.getPosix(init.environ, "DDSZ_RELIABLE") != null;
        const topic_name = std.process.Environ.getPosix(init.environ, "DDSZ_TOPIC") orelse "DDSPerfDataKS";
        const writer = try participant.createWriter(topic_name, "KeyedSeq", .{
            .qos = .{
                .reliability = .{ .kind = if (reliable) .reliable else .best_effort },
                .history = .{ .kind = .keep_last, .depth = 8 },
            },
            .with_key = true,
        });
        const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var seq: u32 = 0;
        var last_report: i64 = 0;
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(allocator);
        const baggage = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
        while (ddsz.rtps.types.monotonicNanos() < deadline) {
            try participant.step(5);
            const now = ddsz.rtps.types.monotonicNanos();
            if (now - last_report > std.time.ns_per_s) {
                last_report = now;
                std.debug.print("matched readers={d} remote endpoints={d} seq={d}\n", .{ writer.matched.items.len, participant.remoteEndpointCount(), seq });
            }
            payload.clearRetainingCapacity();
            var enc = try ddsz.cdr.beginEncapsulated(allocator, &payload, .cdr_le);
            try enc.writeU32(seq);
            try enc.writeU32(0);
            try enc.write(@as([]const u8, &baggage));
            try writer.write(payload.items);
            seq +%= 1;
            ddsz.transport.sleepMs(10);
        }
        std.debug.print("done seq={d} matched={d}\n", .{ seq, writer.matched.items.len });
        return;
    }

    if (std.mem.eql(u8, mode, "dump-type-info")) {
        // Oracle helper: print every discovered endpoint and the
        // PID_TYPE_INFORMATION a peer advertises in SEDP, so it can be
        // embedded as a byte-exact XTypes reference. Endpoints without
        // TypeInformation (for example ROS 2 service request/reply topics)
        // are printed too, which makes the mode useful for discovering the
        // DDS topic and type names a vendor chose.
        var dumped = std.AutoHashMapUnmanaged(ddsz.Guid, void){};
        defer dumped.deinit(allocator);
        const dump_deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        while (ddsz.rtps.types.monotonicNanos() < dump_deadline) {
            try participant.step(50);
            const infos = try participant.snapshotEndpoints(allocator);
            defer ddsz.Participant.freeEndpointSnapshot(allocator, infos);
            for (infos) |info| {
                const result = try dumped.getOrPut(allocator, info.guid);
                if (result.found_existing) continue;
                std.debug.print("endpoint kind={s} topic=\"{s}\" type=\"{s}\" type-info-bytes={d}\n", .{
                    @tagName(info.kind),
                    info.topic_name,
                    info.type_name,
                    info.type_information.len,
                });
                if (info.type_information.len == 0) continue;
                std.debug.print("type-info topic=\"{s}\" type=\"{s}\" kind={s} bytes={d}\n", .{
                    info.topic_name,
                    info.type_name,
                    @tagName(info.kind),
                    info.type_information.len,
                });
                for (info.type_information) |b| std.debug.print("{x:0>2}", .{b});
                std.debug.print("\n", .{});
                if (ddsz.dds.xtypes.parseTypeInformation(info.type_information)) |ti| {
                    std.debug.print("  parsed minimal=", .{});
                    switch (ti.minimal) {
                        .hash => |h| for (h.bytes) |b| std.debug.print("{x:0>2}", .{b}),
                        else => std.debug.print("none", .{}),
                    }
                    std.debug.print(" complete=", .{});
                    switch (ti.complete) {
                        .hash => |h| for (h.bytes) |b| std.debug.print("{x:0>2}", .{b}),
                        else => std.debug.print("none", .{}),
                    }
                    std.debug.print("\n", .{});
                }
            }
        }
        const objects = try participant.snapshotTypeObjects(allocator);
        defer ddsz.Participant.freeTypeObjectSnapshot(allocator, objects);
        for (objects) |object| {
            std.debug.print("type-object hash=", .{});
            for (object.hash) |b| std.debug.print("{x:0>2}", .{b});
            std.debug.print(" bytes={d}\n", .{object.object.len});
            for (object.object) |b| std.debug.print("{x:0>2}", .{b});
            std.debug.print("\n", .{});
        }
        return;
    }

    if (std.mem.eql(u8, mode, "ros2-service-dump")) {
        const service = args_it.next() orelse return error.InvalidArguments;
        const reply = if (args_it.next()) |side| std.mem.eql(u8, side, "reply") else false;
        const topic = if (reply)
            try ddsz.dds.rpc.ros2ReplyTopic(allocator, service)
        else
            try ddsz.dds.rpc.ros2RequestTopic(allocator, service);
        defer allocator.free(topic);
        const type_name = if (reply)
            "example_interfaces::srv::dds_::AddTwoInts_Response_"
        else
            "example_interfaces::srv::dds_::AddTwoInts_Request_";
        const reader = try participant.createReader(topic, type_name, .{
            .qos = .{
                .reliability = .{ .kind = .reliable },
                .history = .{ .kind = .keep_last, .depth = 10 },
            },
        });
        defer participant.destroyReader(reader);
        const dump_deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        while (ddsz.rtps.types.monotonicNanos() < dump_deadline) {
            try participant.step(50);
            while (reader.take(allocator)) |sample| {
                defer allocator.free(sample.payload);
                std.debug.print("ros2-{s} bytes={d} sn={d}\n", .{ if (reply) "reply" else "request", sample.payload.len, sample.sn.toI64() });
                for (sample.payload) |b| std.debug.print("{x:0>2}", .{b});
                std.debug.print("\n", .{});
            }
        }
        return;
    }

    if (std.mem.eql(u8, mode, "ros2-service-client")) {
        const service = args_it.next() orelse return error.InvalidArguments;
        const a = try std.fmt.parseInt(i64, args_it.next() orelse "1", 10);
        const b = try std.fmt.parseInt(i64, args_it.next() orelse "2", 10);
        const dialect: ddsz.dds.rpc.Ros2Dialect = if (args_it.next()) |name|
            if (std.mem.eql(u8, name, "cyclone") or std.mem.eql(u8, name, "cyclonedds"))
                .cyclonedds
            else
                .fastdds
        else
            .fastdds;
        const Req = struct { a: i64, b: i64 };
        const Rep = struct { sum: i64 };
        var client = try ddsz.dds.rpc.Ros2Client(Req, Rep).init(&participant, service, .{
            .dialect = dialect,
            .request_type = "example_interfaces::srv::dds_::AddTwoInts_Request_",
            .reply_type = "example_interfaces::srv::dds_::AddTwoInts_Response_",
        });
        defer client.deinit();
        const reply = client.call(.{ .a = a, .b = b }, @intCast(seconds * std.time.ms_per_s)) catch |err| {
            std.debug.print("ros2-service call failed: {t}\n", .{err});
            return err;
        };
        std.debug.print("ros2-service sum={d}\n", .{reply.sum});
        return;
    }

    if (std.mem.eql(u8, mode, "ros2-service-server")) {
        const service = args_it.next() orelse return error.InvalidArguments;
        const Req = struct { a: i64, b: i64 };
        const Rep = struct { sum: i64 };
        const Context = struct {
            fn handle(_: ?*anyopaque, request: *const Req) Rep {
                return .{ .sum = request.a + request.b };
            }
        };
        var server = try ddsz.dds.rpc.Ros2Service(Req, Rep).init(&participant, service, .{
            .request_type = "example_interfaces::srv::dds_::AddTwoInts_Request_",
            .reply_type = "example_interfaces::srv::dds_::AddTwoInts_Response_",
        }, null, Context.handle);
        defer server.deinit();
        const server_deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
        var handled: u64 = 0;
        while (ddsz.rtps.types.monotonicNanos() < server_deadline) {
            if (try server.serve(100)) handled += 1;
        }
        std.debug.print("ros2-service handled={d}\n", .{handled});
        return;
    }

    const deadline = ddsz.rtps.types.monotonicNanos() + @as(i64, @intCast(seconds)) * std.time.ns_per_s;
    var seen = std.AutoHashMapUnmanaged(ddsz.GuidPrefix, void){};
    defer seen.deinit(allocator);

    while (ddsz.rtps.types.monotonicNanos() < deadline) {
        try participant.step(100);
        const peers = try participant.snapshotParticipants(allocator);
        defer allocator.free(peers);
        for (peers) |peer| {
            const result = try seen.getOrPut(allocator, peer.guid_prefix);
            if (!result.found_existing) {
                std.debug.print("discovered {f} name=\"{s}\" meta_unicast={?} default_unicast={?} meta_tcp={?} default_tcp={?}\n", .{
                    peer.guid_prefix,
                    peer.name(),
                    peer.metatraffic_unicast,
                    peer.default_unicast,
                    peer.metatraffic_unicast_tcp,
                    peer.default_unicast_tcp,
                });
            }
        }
    }
    if (std.mem.eql(u8, mode, "listen")) {
        std.debug.print("total peers={d}\n", .{seen.count()});
    }
}
