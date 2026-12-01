//! FastDDS-compatible Discovery Server (server side).
//!
//! Clients announce their SPDP to the server's metatraffic locator instead of
//! multicasting. The server keeps a discovery database of participants and
//! endpoints and relays PDP/SEDP changes to every client, addressed with the
//! server's own GUID prefix.
//!
//! FastDDS clients only accept relayed endpoint data after they have
//! acknowledged the PDP change that introduced its participant, so the server
//! tracks per-client acknowledgements for each relay writer and answers
//! NACKs with retransmissions or GAPs. Each client's own PDP change is never
//! relayed back to it, which is exactly the case the GAP path covers.

const std = @import("std");
const types = @import("../rtps/types.zig");
const wire = @import("../rtps/wire.zig");
const parameter = @import("../rtps/parameter.zig");
const spdp = @import("../discovery/spdp.zig");
const sedp = @import("../discovery/sedp.zig");
const transport = @import("../transport/socket.zig");
const property = @import("property.zig");
const reliable = @import("reliable.zig");
const SpinLock = @import("../sync.zig").SpinLock;

pub const Config = struct {
    prefix: types.GuidPrefix,
    lease: types.Duration = types.Duration.fromMillis(10_000),
    domain_id: u32 = 0,
    domain_tag: []const u8 = "",
    name: []const u8 = "",
    /// Period between heartbeat bursts for the relay writers.
    heartbeat_interval_ns: i64 = std.time.ns_per_s,
    /// Re-send the server's own SPDP at this interval so clients do not let
    /// its lease expire.
    self_refresh_ns: i64 = 3 * std.time.ns_per_s,
    max_participants: usize = 1024,
    /// Optional crash-recovery file. The server writes its participant and
    /// endpoint database here periodically and restores it on startup, so a
    /// restarted server can relay already-discovered participants before
    /// their leases expire.
    backup_path: []const u8 = "",
    /// Other Discovery Servers this server forwards client discovery to.
    /// `peer_server_prefixes` is parallel and supplies each peer's GUID
    /// prefix. Forwarded DATA keeps the original client's GUID prefix, so the
    /// receiving server treats it exactly like a direct client announcement.
    peer_servers: []const transport.Address = &.{},
    peer_server_prefixes: []const types.GuidPrefix = &.{},
    debug: bool = false,
};

const backup_magic = "DDSZDSB1";
const backup_version: u32 = 1;

fn appendU8(list: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, value: u8) !void {
    try list.append(gpa, value);
}

fn appendU16(list: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, value: u16) !void {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, value, .little);
    try list.appendSlice(gpa, &bytes);
}

fn appendU32(list: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try list.appendSlice(gpa, &bytes);
}

fn appendI64(list: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, value: i64) !void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .little);
    try list.appendSlice(gpa, &bytes);
}

fn appendBytes(list: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, bytes: []const u8) !void {
    try appendU32(list, gpa, @intCast(bytes.len));
    try list.appendSlice(gpa, bytes);
}

fn appendAddress(list: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, address: transport.Address) !void {
    try appendU8(list, gpa, @intFromEnum(address.family));
    try appendU8(list, gpa, @intFromEnum(address.kind));
    try list.appendSlice(gpa, &address.ip);
    try list.appendSlice(gpa, &address.ip6);
    try appendU16(list, gpa, address.port);
    try appendU16(list, gpa, address.logical_port);
    try appendU32(list, gpa, address.scope_id);
}

fn appendIdentity(list: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, identity: types.SampleIdentity) !void {
    const guid_bytes = identity.writer_guid.toBytes();
    try list.appendSlice(gpa, &guid_bytes);
    try appendU32(list, gpa, @bitCast(identity.sequence_number.high));
    try appendU32(list, gpa, identity.sequence_number.low);
}

const BackupReader = struct {
    data: []const u8,
    pos: usize = 0,

    fn take(self: *BackupReader, len: usize) ?[]const u8 {
        if (len > self.data.len -| self.pos) return null;
        const bytes = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return bytes;
    }

    fn readU8(self: *BackupReader) ?u8 {
        const bytes = self.take(1) orelse return null;
        return bytes[0];
    }

    fn readU16(self: *BackupReader) ?u16 {
        const bytes = self.take(2) orelse return null;
        return std.mem.readInt(u16, bytes[0..2], .little);
    }

    fn readU32(self: *BackupReader) ?u32 {
        const bytes = self.take(4) orelse return null;
        return std.mem.readInt(u32, bytes[0..4], .little);
    }

    fn readI64(self: *BackupReader) ?i64 {
        const bytes = self.take(8) orelse return null;
        return std.mem.readInt(i64, bytes[0..8], .little);
    }

    fn bytesOwned(self: *BackupReader, gpa: std.mem.Allocator) ?[]u8 {
        const len = self.readU32() orelse return null;
        const bytes = self.take(len) orelse return null;
        return gpa.dupe(u8, bytes) catch null;
    }

    fn address(self: *BackupReader) ?transport.Address {
        const family_byte = self.readU8() orelse return null;
        const kind_byte = self.readU8() orelse return null;
        if (family_byte > @intFromEnum(transport.Address.Family.v6)) return null;
        if (kind_byte > @intFromEnum(transport.Address.Kind.tcp)) return null;
        const ip_bytes = self.take(4) orelse return null;
        const ip6_bytes = self.take(16) orelse return null;
        const port = self.readU16() orelse return null;
        const logical = self.readU16() orelse return null;
        const scope = self.readU32() orelse return null;
        var result = transport.Address{
            .family = @enumFromInt(family_byte),
            .kind = @enumFromInt(kind_byte),
            .port = port,
            .logical_port = logical,
            .scope_id = scope,
        };
        @memcpy(&result.ip, ip_bytes);
        @memcpy(&result.ip6, ip6_bytes);
        return result;
    }

    fn identity(self: *BackupReader) ?types.SampleIdentity {
        const guid_bytes = self.take(16) orelse return null;
        const high = self.readU32() orelse return null;
        const low = self.readU32() orelse return null;
        var bytes: [16]u8 = undefined;
        @memcpy(&bytes, guid_bytes);
        return .{
            .writer_guid = types.Guid.fromBytes(bytes),
            .sequence_number = .{ .high = @bitCast(high), .low = low },
        };
    }
};

const Kind = enum(u8) { pdp, publications, subscriptions };

fn kindWriter(kind: Kind) types.EntityId {
    return switch (kind) {
        .pdp => types.EntityId.spdp_writer,
        .publications => types.EntityId.sedp_publications_writer,
        .subscriptions => types.EntityId.sedp_subscriptions_writer,
    };
}

fn kindReader(kind: Kind) types.EntityId {
    return switch (kind) {
        .pdp => types.EntityId.spdp_reader,
        .publications => types.EntityId.sedp_publications_reader,
        .subscriptions => types.EntityId.sedp_subscriptions_reader,
    };
}

/// The endpoint kind that a relayed change needs on the receiving side: a
/// remote writer is interesting to a local reader and vice versa.
fn oppositeKind(kind: Kind) Kind {
    return switch (kind) {
        .publications => .subscriptions,
        .subscriptions => .publications,
        .pdp => .pdp,
    };
}

const ReaderState = struct {
    rx: reliable.ReliableRxState = .{},
    last_hb_count: i32 = -1,
};

const Peer = struct {
    prefix: types.GuidPrefix,
    is_self: bool = false,
    payload: []u8 = &.{},
    inline_qos: []u8 = &.{},
    identity: types.SampleIdentity = types.SampleIdentity.unknown,
    dest: transport.Address = .{},
    lease_ns: i64 = 10 * std.time.ns_per_s,
    last_seen_ns: i64 = 0,
    /// Targets that have acknowledged the PDP change describing this peer.
    acked_by: std.AutoHashMapUnmanaged(types.GuidPrefix, void) = .empty,
    /// Sequence number of the pending PDP change, if any.
    pending_sn: ?i64 = null,
    /// Reliable receive state for this client's SPDP/SEDP writers.
    pdp_rx: ReaderState = .{},
    sedp_pub_rx: ReaderState = .{},
    sedp_sub_rx: ReaderState = .{},
    /// This target's acknowledgement watermark for our relay writers.
    pdp_acked_through: i64 = 0,
    pub_acked_through: i64 = 0,
    sub_acked_through: i64 = 0,
    /// FastDDS SUPER_CLIENT: receives every discovery change, not only the
    /// endpoints matching its own topics. Learned from PARTICIPANT_TYPE.
    super_client: bool = false,

    fn deinit(self: *Peer, gpa: std.mem.Allocator) void {
        if (self.payload.len != 0) gpa.free(self.payload);
        if (self.inline_qos.len != 0) gpa.free(self.inline_qos);
        self.acked_by.deinit(gpa);
    }
};

const Endpoint = struct {
    guid: types.Guid,
    origin: types.GuidPrefix,
    /// .publications for a remote DataWriter, .subscriptions for a reader.
    kind: Kind,
    topic: []u8,
    payload: []u8,
    inline_qos: []u8,
    identity: types.SampleIdentity = types.SampleIdentity.unknown,
    acked_by: std.AutoHashMapUnmanaged(types.GuidPrefix, void) = .empty,
    pending_sn: ?i64 = null,

    fn deinit(self: *Endpoint, gpa: std.mem.Allocator) void {
        gpa.free(self.topic);
        gpa.free(self.payload);
        if (self.inline_qos.len != 0) gpa.free(self.inline_qos);
        self.acked_by.deinit(gpa);
    }
};

const Change = struct {
    sn: i64,
    kind: Kind,
    /// Participant that generated the data. Relayed data is never sent back
    /// to this participant.
    origin: types.GuidPrefix,
    endpoint: ?types.Guid = null,
    topic: []u8 = &.{},
    payload: []u8 = &.{},
    inline_qos: []u8 = &.{},
    /// Targets this change has been sent to at least once.
    sent: std.AutoHashMapUnmanaged(types.GuidPrefix, void) = .empty,
    /// Targets that acknowledged this change.
    acked: std.AutoHashMapUnmanaged(types.GuidPrefix, void) = .empty,
    /// The server's own PDP change is never pruned; it is re-sent
    /// periodically so clients keep the server lease alive.
    permanent: bool = false,
    /// Endpoint disposals have no topic; send them to every target that knows
    /// the origin.
    broadcast: bool = false,
    /// Key-only DATA (a dispose): send the K flag with the serialized key and
    /// no data flag.
    key_only: bool = false,

    fn deinit(self: *Change, gpa: std.mem.Allocator) void {
        if (self.topic.len != 0) gpa.free(self.topic);
        if (self.payload.len != 0) gpa.free(self.payload);
        if (self.inline_qos.len != 0) gpa.free(self.inline_qos);
        self.sent.deinit(gpa);
        self.acked.deinit(gpa);
    }
};

pub const Server = struct {
    gpa: std.mem.Allocator,
    cfg: Config,
    peers: std.AutoHashMapUnmanaged(types.GuidPrefix, *Peer) = .empty,
    endpoints: std.AutoHashMapUnmanaged(types.Guid, *Endpoint) = .empty,
    pdp_changes: std.ArrayListUnmanaged(*Change) = .empty,
    pub_changes: std.ArrayListUnmanaged(*Change) = .empty,
    sub_changes: std.ArrayListUnmanaged(*Change) = .empty,
    next_pdp_sn: i64 = 1,
    next_pub_sn: i64 = 1,
    next_sub_sn: i64 = 1,
    hb_count: [3]i32 = .{ 0, 0, 0 },
    last_tick_ns: i64 = 0,
    last_hb_ns: i64 = 0,
    last_self_refresh_ns: i64 = 0,
    self_sn: ?i64 = null,
    tx_buf: std.ArrayListUnmanaged(u8) = .empty,
    last_backup_ns: i64 = 0,
    mutex: SpinLock = .{},
    /// Optional owner callback used to send datagrams. The participant routes
    /// UDP, IPv6 and TCP destinations; without it the server writes to the
    /// UDP metatraffic socket passed to `onData`/`tick`.
    send_ctx: ?*anyopaque = null,
    send_fn: ?*const fn (ctx: *anyopaque, dest: transport.Address, bytes: []const u8) void = null,

    pub fn init(gpa: std.mem.Allocator, cfg: Config) !*Server {
        const self = try gpa.create(Server);
        self.* = .{ .gpa = gpa, .cfg = cfg };
        self.load();
        return self;
    }

    /// Number of participants in the server database, including the server
    /// itself.
    pub fn peerCount(self: *Server) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.peers.count();
    }

    /// Number of remote endpoints in the server database.
    pub fn endpointCount(self: *Server) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.endpoints.count();
    }

    /// Route outgoing datagrams through `send_fn` instead of the UDP socket
    /// passed to `onData`/`tick`.
    pub fn setSendContext(
        self: *Server,
        ctx: *anyopaque,
        send_fn: *const fn (ctx: *anyopaque, dest: transport.Address, bytes: []const u8) void,
    ) void {
        self.send_ctx = ctx;
        self.send_fn = send_fn;
    }

    pub fn hasSendContext(self: *const Server) bool {
        return self.send_fn != null;
    }

    fn send(self: *Server, socket: *transport.Socket, dest: transport.Address, bytes: []const u8) void {
        if (self.send_fn) |send_fn| {
            send_fn(self.send_ctx.?, dest, bytes);
            return;
        }
        socket.sendTo(dest, bytes) catch {};
    }

    /// Write the participant/endpoint database to `cfg.backup_path`. The file
    /// is written to a temporary name and renamed, so a crash mid-write never
    /// leaves a truncated backup.
    pub fn save(self: *Server) !void {
        if (self.cfg.backup_path.len == 0) return;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        defer buf.deinit(self.gpa);
        self.mutex.lock();
        defer self.mutex.unlock();
        try buf.appendSlice(self.gpa, backup_magic);
        try appendU32(&buf, self.gpa, backup_version);
        var peer_count: u32 = 0;
        var pit = self.peers.valueIterator();
        while (pit.next()) |peer| {
            if (!peer.*.is_self) peer_count += 1;
        }
        try appendU32(&buf, self.gpa, peer_count);
        pit = self.peers.valueIterator();
        while (pit.next()) |peer| {
            if (peer.*.is_self) continue;
            try buf.appendSlice(self.gpa, &peer.*.prefix.bytes);
            try appendAddress(&buf, self.gpa, peer.*.dest);
            try appendI64(&buf, self.gpa, peer.*.lease_ns);
            try appendBytes(&buf, self.gpa, peer.*.payload);
            try appendBytes(&buf, self.gpa, peer.*.inline_qos);
            try appendIdentity(&buf, self.gpa, peer.*.identity);
        }
        try appendU32(&buf, self.gpa, @intCast(self.endpoints.count()));
        var eit = self.endpoints.valueIterator();
        while (eit.next()) |endpoint| {
            const guid_bytes = endpoint.*.guid.toBytes();
            try buf.appendSlice(self.gpa, &guid_bytes);
            try buf.appendSlice(self.gpa, &endpoint.*.origin.bytes);
            try appendU8(&buf, self.gpa, @intFromEnum(endpoint.*.kind));
            try appendBytes(&buf, self.gpa, endpoint.*.topic);
            try appendBytes(&buf, self.gpa, endpoint.*.payload);
            try appendBytes(&buf, self.gpa, endpoint.*.inline_qos);
            try appendIdentity(&buf, self.gpa, endpoint.*.identity);
        }

        const path_z = try self.gpa.dupeZ(u8, self.cfg.backup_path);
        defer self.gpa.free(path_z);
        const tmp_z = try std.fmt.allocPrintSentinel(self.gpa, "{s}.tmp", .{self.cfg.backup_path}, 0);
        defer self.gpa.free(tmp_z);
        const fd_rc = std.os.linux.open(tmp_z.ptr, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = true,
            .CLOEXEC = true,
        }, 0o600);
        if (std.os.linux.errno(fd_rc) != .SUCCESS) return error.BackupFailed;
        const fd: i32 = @intCast(fd_rc);
        var off: usize = 0;
        while (off < buf.items.len) {
            const written = std.os.linux.write(fd, buf.items.ptr + off, buf.items.len - off);
            if (std.os.linux.errno(written) != .SUCCESS or written == 0) {
                _ = std.os.linux.close(fd);
                return error.BackupFailed;
            }
            off += written;
        }
        _ = std.os.linux.close(fd);
        if (std.os.linux.errno(std.os.linux.rename(tmp_z.ptr, path_z.ptr)) != .SUCCESS) {
            return error.BackupFailed;
        }
    }

    /// Restore a database written by `save`. Malformed or truncated files are
    /// ignored; the server then starts with an empty database.
    fn load(self: *Server) void {
        if (self.cfg.backup_path.len == 0) return;
        const path_z = self.gpa.dupeZ(u8, self.cfg.backup_path) catch return;
        defer self.gpa.free(path_z);
        const fd_rc = std.os.linux.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (std.os.linux.errno(fd_rc) != .SUCCESS) return;
        const fd: i32 = @intCast(fd_rc);
        defer _ = std.os.linux.close(fd);

        var data: std.ArrayListUnmanaged(u8) = .empty;
        defer data.deinit(self.gpa);
        var chunk: [65536]u8 = undefined;
        while (true) {
            const n = std.os.linux.read(fd, &chunk, chunk.len);
            if (std.os.linux.errno(n) != .SUCCESS) return;
            if (n == 0) break;
            data.appendSlice(self.gpa, chunk[0..n]) catch return;
            if (data.items.len > 64 * 1024 * 1024) return;
        }

        var r = BackupReader{ .data = data.items };
        const magic = r.take(backup_magic.len) orelse return;
        if (!std.mem.eql(u8, magic, backup_magic)) return;
        const version = r.readU32() orelse return;
        if (version != backup_version) return;

        self.mutex.lock();
        defer self.mutex.unlock();
        const peer_count = r.readU32() orelse return;
        var i: u32 = 0;
        while (i < peer_count) : (i += 1) {
            const prefix_bytes = r.take(12) orelse return;
            var prefix: types.GuidPrefix = undefined;
            @memcpy(&prefix.bytes, prefix_bytes);
            const dest = r.address() orelse return;
            const lease_ns = r.readI64() orelse return;
            const payload = r.bytesOwned(self.gpa) orelse return;
            const qos = r.bytesOwned(self.gpa) orelse {
                self.gpa.free(payload);
                return;
            };
            const identity = r.identity() orelse {
                self.gpa.free(payload);
                self.gpa.free(qos);
                return;
            };
            if (prefix.eql(self.cfg.prefix)) {
                self.gpa.free(payload);
                self.gpa.free(qos);
                continue;
            }
            const peer = self.getOrCreatePeer(prefix, dest) orelse {
                self.gpa.free(payload);
                self.gpa.free(qos);
                continue;
            };
            if (peer.payload.len != 0) self.gpa.free(peer.payload);
            if (peer.inline_qos.len != 0) self.gpa.free(peer.inline_qos);
            peer.payload = payload;
            peer.inline_qos = qos;
            peer.identity = identity;
            peer.lease_ns = lease_ns;
            peer.last_seen_ns = types.monotonicNanos();
        }

        const endpoint_count = r.readU32() orelse return;
        i = 0;
        while (i < endpoint_count) : (i += 1) {
            const guid_bytes = r.take(16) orelse return;
            const origin_bytes = r.take(12) orelse return;
            const kind_byte = r.readU8() orelse return;
            const topic = r.bytesOwned(self.gpa) orelse return;
            const payload = r.bytesOwned(self.gpa) orelse {
                self.gpa.free(topic);
                return;
            };
            const qos = r.bytesOwned(self.gpa) orelse {
                self.gpa.free(topic);
                self.gpa.free(payload);
                return;
            };
            const identity = r.identity() orelse {
                self.gpa.free(topic);
                self.gpa.free(payload);
                self.gpa.free(qos);
                return;
            };
            if (kind_byte > @intFromEnum(Kind.subscriptions)) {
                self.gpa.free(topic);
                self.gpa.free(payload);
                self.gpa.free(qos);
                continue;
            }
            var guid_bytes_array: [16]u8 = undefined;
            @memcpy(&guid_bytes_array, guid_bytes);
            const guid = types.Guid.fromBytes(guid_bytes_array);
            var origin: types.GuidPrefix = undefined;
            @memcpy(&origin.bytes, origin_bytes);
            if (self.endpoints.contains(guid)) {
                self.gpa.free(topic);
                self.gpa.free(payload);
                self.gpa.free(qos);
                continue;
            }
            const endpoint = self.gpa.create(Endpoint) catch {
                self.gpa.free(topic);
                self.gpa.free(payload);
                self.gpa.free(qos);
                continue;
            };
            endpoint.* = .{
                .guid = guid,
                .origin = origin,
                .kind = @enumFromInt(kind_byte),
                .topic = topic,
                .payload = payload,
                .inline_qos = qos,
                .identity = identity,
            };
            self.endpoints.put(self.gpa, guid, endpoint) catch {
                endpoint.deinit(self.gpa);
                self.gpa.destroy(endpoint);
                continue;
            };
        }
    }

    fn log(self: *Server, comptime fmt: []const u8, args: anytype) void {
        if (!self.cfg.debug) return;
        std.debug.print("[ds-server] " ++ fmt ++ "\n", args);
    }

    pub fn deinit(self: *Server) void {
        if (self.cfg.backup_path.len != 0) self.save() catch {};
        var pit = self.peers.valueIterator();
        while (pit.next()) |peer| {
            peer.*.deinit(self.gpa);
            self.gpa.destroy(peer.*);
        }
        self.peers.deinit(self.gpa);
        var eit = self.endpoints.valueIterator();
        while (eit.next()) |endpoint| {
            endpoint.*.deinit(self.gpa);
            self.gpa.destroy(endpoint.*);
        }
        self.endpoints.deinit(self.gpa);
        for ([_]*std.ArrayListUnmanaged(*Change){
            &self.pdp_changes,
            &self.pub_changes,
            &self.sub_changes,
        }) |list| {
            for (list.items) |change| {
                change.deinit(self.gpa);
                self.gpa.destroy(change);
            }
            list.deinit(self.gpa);
        }
        self.tx_buf.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Install the server's own SPDP payload and create its permanent relay
    /// change. Called once the participant knows its metatraffic locator.
    pub fn setSelfPayload(self: *Server, payload: []const u8) !void {
        const peer = try self.gpa.create(Peer);
        errdefer self.gpa.destroy(peer);
        peer.* = .{
            .prefix = self.cfg.prefix,
            .is_self = true,
            .last_seen_ns = types.monotonicNanos(),
        };
        peer.payload = try self.gpa.dupe(u8, payload);
        errdefer self.gpa.free(peer.payload);
        var qos_buf: std.ArrayList(u8) = .empty;
        defer qos_buf.deinit(self.gpa);
        try buildSampleIdentityQos(self.gpa, &qos_buf, .{
            .writer_guid = types.Guid.init(self.cfg.prefix, types.EntityId.spdp_writer),
            .sequence_number = types.SequenceNumber.fromI64(1),
        });
        peer.inline_qos = try self.gpa.dupe(u8, qos_buf.items);
        errdefer self.gpa.free(peer.inline_qos);
        try self.peers.put(self.gpa, self.cfg.prefix, peer);
        self.self_sn = try self.createChange(.pdp, self.cfg.prefix, null, &.{}, peer.payload, peer.inline_qos, true, false);
    }

    fn history(self: *Server, kind: Kind) *std.ArrayListUnmanaged(*Change) {
        return switch (kind) {
            .pdp => &self.pdp_changes,
            .publications => &self.pub_changes,
            .subscriptions => &self.sub_changes,
        };
    }

    fn nextSn(self: *Server, kind: Kind) *i64 {
        return switch (kind) {
            .pdp => &self.next_pdp_sn,
            .publications => &self.next_pub_sn,
            .subscriptions => &self.next_sub_sn,
        };
    }

    fn createChange(
        self: *Server,
        kind: Kind,
        origin: types.GuidPrefix,
        endpoint: ?types.Guid,
        topic: []const u8,
        payload: []const u8,
        inline_qos: []const u8,
        permanent: bool,
        broadcast: bool,
    ) !i64 {
        const change = try self.gpa.create(Change);
        errdefer self.gpa.destroy(change);
        change.* = .{
            .sn = self.nextSn(kind).*,
            .kind = kind,
            .origin = origin,
            .endpoint = endpoint,
            .permanent = permanent,
            .broadcast = broadcast,
        };
        self.nextSn(kind).* += 1;
        errdefer self.freeChangeFields(change);
        if (topic.len != 0) change.topic = try self.gpa.dupe(u8, topic);
        if (payload.len != 0) change.payload = try self.gpa.dupe(u8, payload);
        if (inline_qos.len != 0) change.inline_qos = try self.gpa.dupe(u8, inline_qos);
        try self.history(kind).append(self.gpa, change);
        return change.sn;
    }

    fn freeChangeFields(self: *Server, change: *Change) void {
        change.deinit(self.gpa);
    }

    /// Create a key-only disposal change. The serialized key is the 16-byte
    /// GUID; the instance handle also travels in the inline QoS key hash, so
    /// both FastDDS and ddsz can resolve it even though the payload is not a
    /// parameter list.
    fn createDisposeChange(
        self: *Server,
        kind: Kind,
        origin: types.GuidPrefix,
        endpoint: ?types.Guid,
        guid: types.Guid,
    ) !i64 {
        var qos_buf: std.ArrayList(u8) = .empty;
        defer qos_buf.deinit(self.gpa);
        try buildDisposeQos(self.gpa, &qos_buf, guid);
        const key_bytes = guid.toBytes();
        const sn = try self.createChange(kind, origin, endpoint, &.{}, &key_bytes, qos_buf.items, false, true);
        if (self.findChange(kind, sn)) |change| change.key_only = true;
        return sn;
    }

    fn findChange(self: *Server, kind: Kind, sn: i64) ?*Change {
        for (self.history(kind).items) |change| {
            if (change.sn == sn) return change;
        }
        return null;
    }

    fn removeChange(self: *Server, kind: Kind, sn: i64) void {
        const list = self.history(kind);
        for (list.items, 0..) |change, index| {
            if (change.sn != sn) continue;
            _ = list.orderedRemove(index);
            change.deinit(self.gpa);
            self.gpa.destroy(change);
            return;
        }
    }

    fn getOrCreatePeer(self: *Server, prefix: types.GuidPrefix, src: transport.Address) ?*Peer {
        if (self.peers.get(prefix)) |peer| return peer;
        if (self.peers.count() >= self.cfg.max_participants) return null;
        const peer = self.gpa.create(Peer) catch return null;
        peer.* = .{
            .prefix = prefix,
            .dest = src,
            .last_seen_ns = types.monotonicNanos(),
        };
        self.peers.put(self.gpa, prefix, peer) catch {
            self.gpa.destroy(peer);
            return null;
        };
        self.log("new peer {f}", .{prefix});
        return peer;
    }

    fn removePeer(self: *Server, socket: *transport.Socket, prefix: types.GuidPrefix) void {
        if (!self.peers.contains(prefix)) return;
        // Relay the disposal before dropping the participant's state.
        _ = self.createDisposeChange(
            .pdp,
            prefix,
            null,
            types.Guid.init(prefix, types.EntityId.participant),
        ) catch 0;
        self.removeEndpointsOf(prefix);
        if (self.peers.fetchRemove(prefix)) |entry| {
            entry.value.deinit(self.gpa);
            self.gpa.destroy(entry.value);
        }
        self.relayPass(socket);
    }

    fn removeEndpointsOf(self: *Server, prefix: types.GuidPrefix) void {
        var doomed: [64]types.Guid = undefined;
        var count: usize = 0;
        var it = self.endpoints.valueIterator();
        while (it.next()) |endpoint| {
            if (!endpoint.*.origin.eql(prefix)) continue;
            if (count == doomed.len) break;
            doomed[count] = endpoint.*.guid;
            count += 1;
        }
        for (doomed[0..count]) |guid| {
            if (self.endpoints.fetchRemove(guid)) |entry| {
                entry.value.deinit(self.gpa);
                self.gpa.destroy(entry.value);
            }
        }
    }

    fn removeEndpoint(self: *Server, socket: *transport.Socket, guid: types.Guid) void {
        const endpoint = self.endpoints.get(guid) orelse return;
        const origin = endpoint.origin;
        const kind = endpoint.kind;
        _ = self.createDisposeChange(kind, origin, guid, guid) catch 0;
        if (self.endpoints.fetchRemove(guid)) |entry| {
            entry.value.deinit(self.gpa);
            self.gpa.destroy(entry.value);
        }
        self.relayPass(socket);
    }

    /// The server's reliable PDP/SEDP readers acknowledge client writers.
    fn sendAck(self: *Server, socket: *transport.Socket, peer: *Peer, kind: Kind) void {
        const state = switch (kind) {
            .pdp => &peer.pdp_rx,
            .publications => &peer.sedp_pub_rx,
            .subscriptions => &peer.sedp_sub_rx,
        };
        var set = state.rx.missingSet();
        const count = state.rx.nextCount();
        self.mutex.lock();
        defer self.mutex.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = wire.Builder.init(self.gpa, &self.tx_buf, self.cfg.prefix, .little) catch return;
        builder.addInfoDst(peer.prefix) catch return;
        builder.addAckNack(kindReader(kind), kindWriter(kind), &set, count, set.num_bits == 0) catch return;
        self.send(socket, peer.dest, self.tx_buf.items);
    }

    fn sendData(
        self: *Server,
        socket: *transport.Socket,
        dest: transport.Address,
        dst_prefix: types.GuidPrefix,
        kind: Kind,
        sn: i64,
        inline_qos: []const u8,
        payload: []const u8,
        key: bool,
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = wire.Builder.init(self.gpa, &self.tx_buf, self.cfg.prefix, .little) catch return;
        builder.addInfoDst(dst_prefix) catch return;
        builder.addInfoTimestamp(types.Timestamp.now()) catch return;
        builder.addData(
            kindReader(kind),
            kindWriter(kind),
            types.SequenceNumber.fromI64(sn),
            if (inline_qos.len != 0) inline_qos else null,
            payload,
            key,
        ) catch |err| {
            self.log("build data failed: {t}", .{err});
            return;
        };
        self.send(socket, dest, self.tx_buf.items);
    }

    fn nextHbCount(self: *Server, kind: Kind) i32 {
        const index: usize = switch (kind) {
            .pdp => 0,
            .publications => 1,
            .subscriptions => 2,
        };
        return @import("../rtps/count.zig").advance(&self.hb_count[index]);
    }

    fn sendHeartbeat(
        self: *Server,
        socket: *transport.Socket,
        dest: transport.Address,
        dst_prefix: types.GuidPrefix,
        kind: Kind,
        first: i64,
        last: i64,
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = wire.Builder.init(self.gpa, &self.tx_buf, self.cfg.prefix, .little) catch return;
        builder.addInfoDst(dst_prefix) catch return;
        const count = self.nextHbCount(kind);
        builder.addHeartbeat(
            kindReader(kind),
            kindWriter(kind),
            types.SequenceNumber.fromI64(first),
            types.SequenceNumber.fromI64(last),
            count,
            false,
            false,
        ) catch return;
        self.send(socket, dest, self.tx_buf.items);
    }

    /// Send a GAP covering the inclusive range [start, end].
    fn sendGap(
        self: *Server,
        socket: *transport.Socket,
        dest: transport.Address,
        dst_prefix: types.GuidPrefix,
        kind: Kind,
        start: i64,
        end: i64,
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.tx_buf.clearRetainingCapacity();
        var builder = wire.Builder.init(self.gpa, &self.tx_buf, self.cfg.prefix, .little) catch return;
        builder.addInfoDst(dst_prefix) catch return;
        var set = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(end + 1));
        builder.addGap(
            kindReader(kind),
            kindWriter(kind),
            types.SequenceNumber.fromI64(start),
            &set,
        ) catch |err| {
            self.log("build gap failed: {t}", .{err});
            return;
        };
        self.send(socket, dest, self.tx_buf.items);
        self.log("gap sent dest={f} start={d} end={d}", .{ dest, start, end });
    }

    fn historyRange(self: *Server, kind: Kind) struct { first: i64, last: i64 } {
        const list = self.history(kind);
        if (list.items.len == 0) {
            const next = self.nextSn(kind).*;
            return .{ .first = next, .last = next - 1 };
        }
        var first: i64 = std.math.maxInt(i64);
        for (list.items) |change| first = @min(first, change.sn);
        return .{ .first = first, .last = self.nextSn(kind).* - 1 };
    }

    fn hasTopic(self: *Server, target: types.GuidPrefix, topic: []const u8, needed: Kind) bool {
        var it = self.endpoints.valueIterator();
        while (it.next()) |endpoint| {
            if (!endpoint.*.origin.eql(target)) continue;
            if (endpoint.*.kind != needed) continue;
            if (std.mem.eql(u8, endpoint.*.topic, topic)) return true;
        }
        return false;
    }

    fn changeRelevantTo(self: *Server, change: *Change, target: types.GuidPrefix) bool {
        if (change.origin.eql(target)) return false;
        if (change.kind == .pdp) return true;
        const origin_peer = self.peers.get(change.origin) orelse return false;
        // A super client receives the server's whole discovery database.
        if (self.peers.get(target)) |target_peer| {
            if (target_peer.super_client) return true;
        }
        if (!origin_peer.acked_by.contains(target)) return false;
        if (change.broadcast) return true;
        if (change.topic.len == 0) return false;
        return self.hasTopic(target, change.topic, oppositeKind(change.kind));
    }

    fn changeFullyAcked(self: *Server, change: *Change) bool {
        if (change.permanent) return false;
        var it = self.peers.valueIterator();
        while (it.next()) |peer| {
            const target = peer.*;
            if (target.is_self) continue;
            if (!self.changeRelevantTo(change, target.prefix)) continue;
            if (!change.acked.contains(target.prefix)) return false;
        }
        return true;
    }

    fn sendChange(self: *Server, socket: *transport.Socket, target: *Peer, change: *Change) void {
        self.sendData(
            socket,
            target.dest,
            target.prefix,
            change.kind,
            change.sn,
            change.inline_qos,
            change.payload,
            change.key_only,
        );
        const range = self.historyRange(change.kind);
        self.sendHeartbeat(socket, target.dest, target.prefix, change.kind, range.first, range.last);
    }

    fn markAcked(self: *Server, change: *Change, target: types.GuidPrefix) void {
        change.acked.put(self.gpa, target, {}) catch {};
        _ = change.sent.remove(target);
        switch (change.kind) {
            .pdp => {
                if (self.peers.get(change.origin)) |origin| {
                    origin.acked_by.put(self.gpa, target, {}) catch {};
                }
            },
            .publications, .subscriptions => {
                if (change.endpoint) |guid| {
                    if (self.endpoints.get(guid)) |endpoint| {
                        endpoint.acked_by.put(self.gpa, target, {}) catch {};
                    }
                }
            },
        }
    }

    /// Create relay changes for participants and endpoints that a target
    /// still needs, send every pending change to the targets that have not
    /// seen it yet, and prune changes acknowledged by all relevant targets.
    fn relayPass(self: *Server, socket: *transport.Socket) void {
        // Participants first: every client must learn every other participant
        // before its endpoints can be relayed.
        var pit = self.peers.valueIterator();
        while (pit.next()) |peer| {
            const participant = peer.*;
            if (participant.is_self or participant.pending_sn != null) continue;
            if (participant.payload.len == 0) continue;
            var tit = self.peers.valueIterator();
            while (tit.next()) |target| {
                const t = target.*;
                if (t.is_self or t.prefix.eql(participant.prefix)) continue;
                if (participant.acked_by.contains(t.prefix)) continue;
                participant.pending_sn = self.createChange(
                    .pdp,
                    participant.prefix,
                    null,
                    &.{},
                    participant.payload,
                    participant.inline_qos,
                    false,
                    false,
                ) catch null;
                self.log("pdp change sn={?d} origin={f} for {f}", .{ participant.pending_sn, participant.prefix, t.prefix });
                break;
            }
        }

        // Endpoints become relevant once the receiving client knows the
        // originating participant and has a matching topic endpoint.
        var eit = self.endpoints.valueIterator();
        while (eit.next()) |endpoint_ptr| {
            const endpoint = endpoint_ptr.*;
            if (endpoint.pending_sn != null) continue;
            const origin_peer = self.peers.get(endpoint.origin) orelse continue;
            var tit = self.peers.valueIterator();
            while (tit.next()) |target| {
                const t = target.*;
                if (t.is_self or t.prefix.eql(endpoint.origin)) continue;
                if (endpoint.acked_by.contains(t.prefix)) continue;
                if (!origin_peer.acked_by.contains(t.prefix)) continue;
                // Super clients learn the whole database, including endpoints
                // whose topics they do not use.
                if (!t.super_client and
                    !self.hasTopic(t.prefix, endpoint.topic, oppositeKind(endpoint.kind))) continue;
                endpoint.pending_sn = self.createChange(
                    endpoint.kind,
                    endpoint.origin,
                    endpoint.guid,
                    endpoint.topic,
                    endpoint.payload,
                    endpoint.inline_qos,
                    false,
                    false,
                ) catch null;
                self.log("sedp change sn={?d} endpoint={f} topic={s} for {f}", .{ endpoint.pending_sn, endpoint.guid, endpoint.topic, t.prefix });
                break;
            }
        }

        // Deliver.
        for ([_]Kind{ .pdp, .publications, .subscriptions }) |kind| {
            for (self.history(kind).items) |change| {
                var tit = self.peers.valueIterator();
                while (tit.next()) |target| {
                    const t = target.*;
                    if (t.is_self) continue;
                    if (change.acked.contains(t.prefix)) continue;
                    if (change.sent.contains(t.prefix)) continue;
                    if (!self.changeRelevantTo(change, t.prefix)) continue;
                    self.log("send {s} sn={d} origin={f} to {f}", .{ @tagName(kind), change.sn, change.origin, t.prefix });
                    self.sendChange(socket, t, change);
                    change.sent.put(self.gpa, t.prefix, {}) catch {};
                }
            }
        }

        // Prune.
        for ([_]Kind{ .pdp, .publications, .subscriptions }) |kind| {
            const list = self.history(kind);
            var index: usize = 0;
            while (index < list.items.len) {
                const change = list.items[index];
                if (!self.changeFullyAcked(change)) {
                    index += 1;
                    continue;
                }
                if (change.kind == .pdp) {
                    if (self.peers.get(change.origin)) |origin| {
                        if (origin.pending_sn != null and origin.pending_sn.? == change.sn) {
                            origin.pending_sn = null;
                        }
                    }
                } else if (change.endpoint) |guid| {
                    if (self.endpoints.get(guid)) |endpoint| {
                        if (endpoint.pending_sn != null and endpoint.pending_sn.? == change.sn) {
                            endpoint.pending_sn = null;
                        }
                    }
                }
                _ = list.orderedRemove(index);
                change.deinit(self.gpa);
                self.gpa.destroy(change);
            }
        }
    }

    fn participantIsSuperClient(self: *Server, raw: []const u8, endian: types.Endian) bool {
        if (raw.len == 0) return false;
        var decoded = property.decode(self.gpa, raw, endian) catch return false;
        defer decoded.deinit(self.gpa);
        const kind = decoded.find("PARTICIPANT_TYPE") orelse return false;
        return std.mem.eql(u8, kind, "SUPER_CLIENT");
    }

    fn participantPropertiesAllowed(
        self: *Server,
        raw: []const u8,
        endian: types.Endian,
    ) bool {
        if (raw.len == 0) return true;
        var decoded = property.decode(self.gpa, raw, endian) catch return false;
        defer decoded.deinit(self.gpa);
        const set = decoded.view();
        var participant_type: ?[]const u8 = null;
        var ds_version: ?[]const u8 = null;
        for (set.properties) |entry| {
            if (std.mem.eql(u8, entry.name, "PARTICIPANT_TYPE")) participant_type = entry.value;
            if (std.mem.eql(u8, entry.name, "DS_VERSION")) ds_version = entry.value;
        }
        if (participant_type) |kind| {
            // Plain participants do not use the discovery server protocol.
            if (std.mem.eql(u8, kind, "SIMPLE")) return false;
        }
        if (ds_version) |version| {
            const parsed = std.fmt.parseFloat(f32, version) catch return false;
            if (parsed < 1.0) return false;
        }
        return true;
    }

    pub fn onData(
        self: *Server,
        socket: *transport.Socket,
        view: wire.DataView,
        src: transport.Address,
        source_prefix: types.GuidPrefix,
    ) bool {
        if (view.writer_id.eql(types.EntityId.spdp_writer)) {
            if (self.onParticipantData(socket, view, src, source_prefix)) {
                self.forwardToPeers(socket, source_prefix, types.EntityId.spdp_reader, view);
                // Replay the participant's known endpoints after its PDP so a
                // peer that receives the forwarded PDP can resolve an SEDP
                // that raced ahead of it (or that it missed earlier).
                self.forwardParticipantEndpoints(socket, source_prefix);
            }
            return true;
        }
        if (view.writer_id.eql(types.EntityId.sedp_publications_writer)) {
            if (self.onEndpointData(socket, view, src, source_prefix, .publications)) {
                self.forwardToPeers(socket, source_prefix, types.EntityId.sedp_publications_reader, view);
            }
            return true;
        }
        if (view.writer_id.eql(types.EntityId.sedp_subscriptions_writer)) {
            if (self.onEndpointData(socket, view, src, source_prefix, .subscriptions)) {
                self.forwardToPeers(socket, source_prefix, types.EntityId.sedp_subscriptions_reader, view);
            }
            return true;
        }
        return false;
    }

    /// Forward one client discovery DATA message to every configured peer
    /// server. The RTPS header keeps the client's GUID prefix, so the peer
    /// sees the original participant; duplicate sequence numbers stop the
    /// forwarding loop when the message comes back.
    fn forwardToPeers(
        self: *Server,
        socket: *transport.Socket,
        source_prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        view: wire.DataView,
    ) void {
        if (self.cfg.peer_servers.len == 0) return;
        for (self.cfg.peer_servers, 0..) |peer_addr, i| {
            if (i >= self.cfg.peer_server_prefixes.len) break;
            const peer_prefix = self.cfg.peer_server_prefixes[i];
            if (peer_prefix.eql(self.cfg.prefix)) continue;
            self.tx_buf.clearRetainingCapacity();
            var builder = wire.Builder.init(self.gpa, &self.tx_buf, source_prefix, .little) catch continue;
            builder.addInfoDst(peer_prefix) catch continue;
            builder.addInfoTimestamp(types.Timestamp.now()) catch continue;
            if (view.payload.len == 0 and !view.hasKey()) {
                builder.addDataControl(reader_id, view.writer_id, view.sn, view.inline_qos) catch continue;
            } else {
                builder.addData(reader_id, view.writer_id, view.sn, view.inline_qos, view.payload, view.hasKey()) catch continue;
            }
            self.send(socket, peer_addr, self.tx_buf.items);
        }
    }

    /// Replay every known endpoint of `source_prefix` to the peer servers.
    fn forwardParticipantEndpoints(self: *Server, socket: *transport.Socket, source_prefix: types.GuidPrefix) void {
        if (self.cfg.peer_servers.len == 0) return;
        var it = self.endpoints.valueIterator();
        while (it.next()) |endpoint_ptr| {
            const endpoint = endpoint_ptr.*;
            if (!endpoint.origin.eql(source_prefix)) continue;
            const reader_id = switch (endpoint.kind) {
                .publications => types.EntityId.sedp_publications_reader,
                .subscriptions => types.EntityId.sedp_subscriptions_reader,
                else => continue,
            };
            const writer_id = kindWriter(endpoint.kind);
            for (self.cfg.peer_servers, 0..) |peer_addr, i| {
                if (i >= self.cfg.peer_server_prefixes.len) break;
                const peer_prefix = self.cfg.peer_server_prefixes[i];
                if (peer_prefix.eql(self.cfg.prefix)) continue;
                self.tx_buf.clearRetainingCapacity();
                var builder = wire.Builder.init(self.gpa, &self.tx_buf, source_prefix, .little) catch continue;
                builder.addInfoDst(peer_prefix) catch continue;
                builder.addInfoTimestamp(types.Timestamp.now()) catch continue;
                const qos: ?[]const u8 = if (endpoint.inline_qos.len != 0) endpoint.inline_qos else null;
                builder.addData(reader_id, writer_id, endpoint.identity.sequence_number, qos, endpoint.payload, false) catch continue;
                self.send(socket, peer_addr, self.tx_buf.items);
            }
        }
    }

    fn onParticipantData(
        self: *Server,
        socket: *transport.Socket,
        view: wire.DataView,
        src: transport.Address,
        source_prefix: types.GuidPrefix,
    ) bool {
        if (source_prefix.eql(self.cfg.prefix)) return false;
        const peer = self.getOrCreatePeer(source_prefix, src) orelse return false;
        const is_new = peer.pdp_rx.rx.note(view.sn.toI64());

        const dispose = spdp.parseDispose(view.inline_qos, view.endian) catch false;
        if (dispose) {
            self.sendAck(socket, peer, .pdp);
            if (is_new) self.removePeer(socket, source_prefix);
            return is_new;
        }
        const parsed = spdp.parseParticipantData(view.payload) catch {
            self.sendAck(socket, peer, .pdp);
            return false;
        };
        if (!parsed.has_participant_guid or !parsed.guid_prefix.eql(source_prefix)) {
            self.sendAck(socket, peer, .pdp);
            return false;
        }
        if (parsed.has_domain_id and parsed.domain_id != self.cfg.domain_id) {
            self.sendAck(socket, peer, .pdp);
            return false;
        }
        if (!std.mem.eql(u8, parsed.domain_tag, self.cfg.domain_tag)) {
            self.sendAck(socket, peer, .pdp);
            return false;
        }
        if (!self.participantPropertiesAllowed(parsed.properties_raw, view.endian)) {
            self.sendAck(socket, peer, .pdp);
            return false;
        }
        // Reply over the address family the client used when possible.
        var dest_resolved = false;
        if (src.family == .v6) {
            if (parsed.metatraffic_unicast_v6) |locator| {
                if (locatorToAddress(locator)) |addr| {
                    peer.dest = addr;
                    dest_resolved = true;
                }
            }
        }
        if (!dest_resolved) {
            if (parsed.metatraffic_unicast) |locator| {
                if (locatorToAddress(locator)) |addr| peer.dest = addr;
            } else if (parsed.metatraffic_unicast_v6) |locator| {
                if (locatorToAddress(locator)) |addr| peer.dest = addr;
            } else if (parsed.metatraffic_unicast_tcp) |locator| {
                if (locatorToAddress(locator)) |addr| peer.dest = addr;
            }
        }

        const changed = peer.payload.len == 0 or !std.mem.eql(u8, peer.payload, view.payload);
        if (changed) {
            const new_payload = self.gpa.dupe(u8, view.payload) catch return false;
            const qos_bytes = view.inline_qos orelse &.{};
            const new_qos = self.gpa.dupe(u8, qos_bytes) catch {
                self.gpa.free(new_payload);
                return false;
            };
            if (peer.payload.len != 0) self.gpa.free(peer.payload);
            if (peer.inline_qos.len != 0) self.gpa.free(peer.inline_qos);
            peer.payload = new_payload;
            peer.inline_qos = new_qos;
            peer.identity = sampleIdentityFromInlineQos(view.inline_qos, view.endian) orelse .{
                .writer_guid = types.Guid.init(source_prefix, types.EntityId.spdp_writer),
                .sequence_number = view.sn,
            };
            peer.acked_by.clearRetainingCapacity();
            peer.pending_sn = null;
            peer.super_client = self.participantIsSuperClient(parsed.properties_raw, view.endian);
        }
        peer.last_seen_ns = types.monotonicNanos();
        peer.lease_ns = parsed.lease_duration.toNanos();
        if (peer.lease_ns <= 0 or parsed.lease_duration.isInfinite()) {
            peer.lease_ns = std.math.maxInt(i64) / 4;
        }
        self.sendAck(socket, peer, .pdp);
        self.relayPass(socket);
        return is_new;
    }

    fn onEndpointData(
        self: *Server,
        socket: *transport.Socket,
        view: wire.DataView,
        src: transport.Address,
        source_prefix: types.GuidPrefix,
        kind: Kind,
    ) bool {
        _ = src;
        const peer = self.peers.get(source_prefix) orelse return false;
        const state = switch (kind) {
            .publications => &peer.sedp_pub_rx,
            .subscriptions => &peer.sedp_sub_rx,
            else => unreachable,
        };
        const is_new = state.rx.note(view.sn.toI64());
        self.sendAck(socket, peer, kind);

        const dispose = spdp.parseDispose(view.inline_qos, view.endian) catch false;
        if (dispose) {
            var guid: ?types.Guid = null;
            if (view.payload.len >= 4) {
                if (sedp.parseEndpointData(view.payload)) |parsed| {
                    if (parsed.has_guid) guid = parsed.guid;
                } else |_| {}
            }
            if (guid == null) guid = guidFromInlineQos(view.inline_qos, view.endian);
            if (guid) |g| {
                if (g.prefix.eql(source_prefix)) self.removeEndpoint(socket, g);
            }
            return is_new;
        }
        const parsed = sedp.parseEndpointData(view.payload) catch return false;
        if (!parsed.has_guid or !parsed.has_topic or !parsed.has_type) return false;
        if (!parsed.guid.prefix.eql(source_prefix)) return false;
        if (parsed.has_incompatible_param or parsed.data_tags_invalid) return false;

        if (self.endpoints.get(parsed.guid)) |endpoint| {
            // Only replace the stored data when the announcement is newer and
            // actually different; periodic retransmissions are duplicates.
            const newer = parsed.has_guid and
                (sampleIdentityFromInlineQos(view.inline_qos, view.endian) orelse types.SampleIdentity{
                    .writer_guid = types.Guid.init(source_prefix, kindWriter(kind)),
                    .sequence_number = view.sn,
                }).sequence_number.toI64() >
                    endpoint.identity.sequence_number.toI64();
            const different = !std.mem.eql(u8, endpoint.payload, view.payload);
            if (newer and different) {
                const new_payload = self.gpa.dupe(u8, view.payload) catch return false;
                const new_topic = self.gpa.dupe(u8, parsed.topic_name) catch {
                    self.gpa.free(new_payload);
                    return false;
                };
                const qos_bytes = view.inline_qos orelse &.{};
                const new_qos = self.gpa.dupe(u8, qos_bytes) catch {
                    self.gpa.free(new_payload);
                    self.gpa.free(new_topic);
                    return false;
                };
                self.gpa.free(endpoint.payload);
                self.gpa.free(endpoint.topic);
                if (endpoint.inline_qos.len != 0) self.gpa.free(endpoint.inline_qos);
                endpoint.payload = new_payload;
                endpoint.topic = new_topic;
                endpoint.inline_qos = new_qos;
                endpoint.identity = sampleIdentityFromInlineQos(view.inline_qos, view.endian) orelse types.SampleIdentity{
                    .writer_guid = types.Guid.init(source_prefix, kindWriter(kind)),
                    .sequence_number = view.sn,
                };
                endpoint.acked_by.clearRetainingCapacity();
                endpoint.pending_sn = null;
            }
            self.relayPass(socket);
            return is_new;
        }

        const endpoint = self.gpa.create(Endpoint) catch return false;
        endpoint.* = .{
            .guid = parsed.guid,
            .origin = source_prefix,
            .kind = kind,
            .topic = self.gpa.dupe(u8, parsed.topic_name) catch {
                self.gpa.destroy(endpoint);
                return false;
            },
            .payload = self.gpa.dupe(u8, view.payload) catch {
                self.gpa.free(endpoint.topic);
                self.gpa.destroy(endpoint);
                return false;
            },
            .inline_qos = &.{},
            .identity = sampleIdentityFromInlineQos(view.inline_qos, view.endian) orelse types.SampleIdentity{
                .writer_guid = types.Guid.init(source_prefix, kindWriter(kind)),
                .sequence_number = view.sn,
            },
        };
        const qos_bytes = view.inline_qos orelse &.{};
        if (qos_bytes.len != 0) {
            endpoint.inline_qos = self.gpa.dupe(u8, qos_bytes) catch &.{};
        }
        self.endpoints.put(self.gpa, parsed.guid, endpoint) catch {
            endpoint.deinit(self.gpa);
            self.gpa.destroy(endpoint);
            return false;
        };
        self.relayPass(socket);
        return is_new;
    }

    pub fn onHeartbeat(
        self: *Server,
        socket: *transport.Socket,
        view: wire.HeartbeatView,
        src: transport.Address,
        source_prefix: types.GuidPrefix,
    ) bool {
        _ = src;
        const kind: Kind = if (view.writer_id.eql(types.EntityId.spdp_writer))
            .pdp
        else if (view.writer_id.eql(types.EntityId.sedp_publications_writer))
            .publications
        else if (view.writer_id.eql(types.EntityId.sedp_subscriptions_writer))
            .subscriptions
        else
            return false;
        const peer = self.peers.get(source_prefix) orelse return true;
        const state = switch (kind) {
            .pdp => &peer.pdp_rx,
            .publications => &peer.sedp_pub_rx,
            .subscriptions => &peer.sedp_sub_rx,
        };
        state.rx.noteHeartbeat(view.first_sn.toI64(), view.last_sn.toI64());
        if (view.count == state.last_hb_count and state.rx.missingSet().isEmpty()) return true;
        state.last_hb_count = view.count;
        self.sendAck(socket, peer, kind);
        return true;
    }

    pub fn onGap(
        self: *Server,
        socket: *transport.Socket,
        view: wire.GapView,
        src: transport.Address,
        source_prefix: types.GuidPrefix,
    ) bool {
        _ = src;
        const kind: Kind = if (view.writer_id.eql(types.EntityId.spdp_writer))
            .pdp
        else if (view.writer_id.eql(types.EntityId.sedp_publications_writer))
            .publications
        else if (view.writer_id.eql(types.EntityId.sedp_subscriptions_writer))
            .subscriptions
        else
            return false;
        const peer = self.peers.get(source_prefix) orelse return true;
        const state = switch (kind) {
            .pdp => &peer.pdp_rx,
            .publications => &peer.sedp_pub_rx,
            .subscriptions => &peer.sedp_sub_rx,
        };
        var sn = view.gap_start.toI64();
        const gap_base = view.gap_list.base.toI64();
        while (sn < gap_base) : (sn += 1) _ = state.rx.markGapSn(sn);
        var bit: u32 = 0;
        while (bit < view.gap_list.num_bits) : (bit += 1) {
            const candidate = gap_base + @as(i64, bit);
            if (view.gap_list.contains(types.SequenceNumber.fromI64(candidate))) {
                _ = state.rx.markGapSn(candidate);
            }
        }
        self.sendAck(socket, peer, kind);
        return true;
    }

    pub fn onAckNack(
        self: *Server,
        socket: *transport.Socket,
        view: wire.AckNackView,
        src: transport.Address,
        source_prefix: types.GuidPrefix,
    ) bool {
        const kind: Kind = if (view.writer_id.eql(types.EntityId.spdp_writer))
            .pdp
        else if (view.writer_id.eql(types.EntityId.sedp_publications_writer))
            .publications
        else if (view.writer_id.eql(types.EntityId.sedp_subscriptions_writer))
            .subscriptions
        else
            return false;
        const target = self.peers.get(source_prefix) orelse return true;
        if (target.is_self) return true;
        _ = src;
        const base = view.sn_set.base.toI64();
        self.log("ack {s} from {f} base={d} bits={d}", .{ @tagName(kind), source_prefix, base, view.sn_set.num_bits });
        switch (kind) {
            .pdp => target.pdp_acked_through = @max(target.pdp_acked_through, base - 1),
            .publications => target.pub_acked_through = @max(target.pub_acked_through, base - 1),
            .subscriptions => target.sub_acked_through = @max(target.sub_acked_through, base - 1),
        }

        for (self.history(kind).items) |change| {
            if (change.sn < base) self.markAcked(change, source_prefix);
        }

        // Answer NACKs with retransmissions for relevant changes and GAPs for
        // everything the target will never receive (its own PDP change,
        // unrelated endpoints, pruned sequence numbers).
        var gap_start: i64 = 0;
        var gap_end: i64 = 0;
        var gap_active = false;
        var bit: u32 = 0;
        while (bit < view.sn_set.num_bits) : (bit += 1) {
            const sn = base + @as(i64, bit);
            if (!view.sn_set.contains(types.SequenceNumber.fromI64(sn))) continue;
            if (self.findChange(kind, sn)) |change| {
                if (self.changeRelevantTo(change, source_prefix)) {
                    self.log("resend {s} sn={d} origin={f} to {f}", .{ @tagName(kind), sn, change.origin, source_prefix });
                    self.sendChange(socket, target, change);
                    change.sent.put(self.gpa, source_prefix, {}) catch {};
                    continue;
                }
                self.log("gap {s} sn={d} origin={f} for {f}", .{ @tagName(kind), sn, change.origin, source_prefix });
            } else {
                self.log("gap {s} sn={d} (missing) for {f}", .{ @tagName(kind), sn, source_prefix });
            }
            if (gap_active and sn == gap_end + 1) {
                gap_end = sn;
            } else {
                if (gap_active) self.sendGap(socket, target.dest, target.prefix, kind, gap_start, gap_end);
                gap_start = sn;
                gap_end = sn;
                gap_active = true;
            }
        }
        if (gap_active) self.sendGap(socket, target.dest, target.prefix, kind, gap_start, gap_end);

        self.relayPass(socket);
        return true;
    }

    pub fn tick(self: *Server, socket: *transport.Socket, now_ns: i64) void {
        if (self.last_tick_ns == 0) self.last_tick_ns = now_ns;

        var expired: [64]types.GuidPrefix = undefined;
        var expired_count: usize = 0;
        var pit = self.peers.valueIterator();
        while (pit.next()) |peer| {
            const participant = peer.*;
            if (participant.is_self) continue;
            if (now_ns - participant.last_seen_ns <= participant.lease_ns) continue;
            if (expired_count == expired.len) break;
            expired[expired_count] = participant.prefix;
            expired_count += 1;
        }
        for (expired[0..expired_count]) |prefix| self.removePeer(socket, prefix);

        if (self.last_self_refresh_ns == 0 or now_ns - self.last_self_refresh_ns >= self.cfg.self_refresh_ns) {
            self.last_self_refresh_ns = now_ns;
            if (self.self_sn) |sn| {
                if (self.findChange(.pdp, sn)) |change| {
                    // Re-send the server's DATA(p) to every client so its
                    // lease does not expire. The logical ack state stays: the
                    // clients already know the server.
                    change.sent.clearRetainingCapacity();
                    change.acked.clearRetainingCapacity();
                }
            }
        }

        if (self.last_hb_ns == 0 or now_ns - self.last_hb_ns >= self.cfg.heartbeat_interval_ns) {
            self.last_hb_ns = now_ns;
            var tit = self.peers.valueIterator();
            while (tit.next()) |peer| {
                const target = peer.*;
                if (target.is_self) continue;
                for ([_]Kind{ .pdp, .publications, .subscriptions }) |kind| {
                    const range = self.historyRange(kind);
                    self.sendHeartbeat(socket, target.dest, target.prefix, kind, range.first, range.last);
                }
            }
        }
        self.relayPass(socket);
        if (self.cfg.backup_path.len != 0 and now_ns - self.last_backup_ns >= std.time.ns_per_s) {
            self.last_backup_ns = now_ns;
            self.save() catch {};
        }
    }
};

fn locatorToAddress(locator: types.Locator) ?transport.Address {
    if (locator.kind == types.Locator.kind_udp_v4) {
        const ip = locator.ip4() orelse return null;
        return .{ .ip = ip, .port = locator.portU16() };
    }
    if (locator.kind == types.Locator.kind_tcp_v4) {
        const ip = locator.ip4Any() orelse return null;
        return .{
            .kind = .tcp,
            .ip = ip,
            .port = locator.portU16(),
            .logical_port = locator.logicalPort(),
        };
    }
    if (locator.kind == types.Locator.kind_udp_v6) {
        const ip = locator.ip6() orelse return null;
        return .{ .family = .v6, .ip6 = ip, .port = locator.portU16() };
    }
    if (locator.kind == types.Locator.kind_tcp_v6) {
        const ip = locator.ip6Any() orelse return null;
        return .{
            .family = .v6,
            .kind = .tcp,
            .ip6 = ip,
            .port = locator.portU16(),
            .logical_port = locator.logicalPort(),
        };
    }
    return null;
}

fn sampleIdentityFromInlineQos(
    qos_bytes: ?[]const u8,
    endian: types.Endian,
) ?types.SampleIdentity {
    const data = qos_bytes orelse return null;
    var it = parameter.Iterator{ .data = data, .endian = endian };
    while (it.next() catch return null) |param| {
        if (param.id == parameter.PID_RELATED_SAMPLE_IDENTITY_CUSTOM or
            param.id == parameter.PID_RELATED_SAMPLE_IDENTITY)
        {
            return types.SampleIdentity.decodeValue(param.value, endian);
        }
    }
    return null;
}

fn guidFromInlineQos(qos_bytes: ?[]const u8, endian: types.Endian) ?types.Guid {
    const data = qos_bytes orelse return null;
    var it = parameter.Iterator{ .data = data, .endian = endian };
    while (it.next() catch return null) |param| {
        if (param.id == parameter.PID_KEY_HASH and param.value.len >= 16) {
            var bytes: [16]u8 = undefined;
            @memcpy(&bytes, param.value[0..16]);
            return types.Guid.fromBytes(bytes);
        }
    }
    return null;
}

fn buildSampleIdentityQos(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    identity: types.SampleIdentity,
) !void {
    var builder = parameter.Builder.init(gpa, buf, .little);
    const bytes = identity.encodeValue(.little);
    try builder.addRaw(parameter.PID_RELATED_SAMPLE_IDENTITY, &bytes);
    try builder.addRaw(parameter.PID_RELATED_SAMPLE_IDENTITY_CUSTOM, &bytes);
    try builder.addSentinel();
}

fn buildDisposeQos(
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    guid: types.Guid,
) !void {
    var builder = parameter.Builder.init(gpa, buf, .little);
    try builder.addRaw(parameter.PID_STATUS_INFO, &parameter.statusInfoBytes(3));
    try builder.addGuid(parameter.PID_KEY_HASH, guid);
    try builder.addSentinel();
}

test "discovery server relay state tracks per-target acknowledgements" {
    const prefix = types.GuidPrefix{ .bytes = .{ 0x44, 0x53, 0, 0x5f, 0x45, 0x50, 0x52, 0x4f, 0x53, 0x49, 0x4d, 0x41 } };
    var server = try Server.init(std.testing.allocator, .{ .prefix = prefix });
    defer server.deinit();
    try server.setSelfPayload(&.{ 0x00, 0x03, 0x00, 0x00 });

    const peer_a = types.GuidPrefix{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } };
    const peer_b = types.GuidPrefix{ .bytes = .{ 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1 } };
    _ = server.getOrCreatePeer(peer_a, .{ .ip = .{ 127, 0, 0, 1 }, .port = 7000 }).?;
    _ = server.getOrCreatePeer(peer_b, .{ .ip = .{ 127, 0, 0, 1 }, .port = 7001 }).?;

    // The server's own PDP change is the first sequence number.
    try std.testing.expectEqual(@as(i64, 1), server.self_sn.?);

    // A relayed participant change is created for the other client.
    const a = server.peers.get(peer_a).?;
    a.payload = try std.testing.allocator.dupe(u8, &.{ 0x00, 0x03, 0x00, 0x00 });
    a.inline_qos = try std.testing.allocator.dupe(u8, &.{});
    a.acked_by.clearRetainingCapacity();
    a.pending_sn = null;

    // Without a socket the relay pass only builds state; use a dummy socket
    // descriptor and expect sends to fail harmlessly.
    var dummy = transport.Socket{ .fd = -1 };
    server.relayPass(&dummy);
    try std.testing.expect(a.pending_sn != null);
    const sn = a.pending_sn.?;
    const change = server.findChange(.pdp, sn).?;
    try std.testing.expect(!change.acked.contains(peer_b));
    try std.testing.expect(change.sent.contains(peer_b));

    // Acknowledge the change: the participant becomes known to peer_b and the
    // change is pruned once every target has acknowledged it.
    server.markAcked(change, peer_b);
    try std.testing.expect(a.acked_by.contains(peer_b));
    server.relayPass(&dummy);
    try std.testing.expect(server.findChange(.pdp, sn) == null);
    try std.testing.expect(a.pending_sn == null);

    // The permanent server change is never pruned.
    const self_change = server.findChange(.pdp, 1).?;
    server.markAcked(self_change, peer_a);
    server.markAcked(self_change, peer_b);
    server.relayPass(&dummy);
    try std.testing.expect(server.findChange(.pdp, 1) != null);
}

test "discovery server dispose and endpoint relevance" {
    const prefix = types.GuidPrefix{ .bytes = .{ 0x44, 0x53, 0, 0x5f, 0x45, 0x50, 0x52, 0x4f, 0x53, 0x49, 0x4d, 0x41 } };
    var server = try Server.init(std.testing.allocator, .{ .prefix = prefix });
    defer server.deinit();
    try server.setSelfPayload(&.{ 0x00, 0x03, 0x00, 0x00 });
    var dummy = transport.Socket{ .fd = -1 };

    const writer_peer = types.GuidPrefix{ .bytes = .{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 } };
    const reader_peer = types.GuidPrefix{ .bytes = .{ 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2 } };
    const wp = server.getOrCreatePeer(writer_peer, .{}).?;
    wp.payload = try std.testing.allocator.dupe(u8, &.{ 0x00, 0x03, 0x00, 0x00 });
    wp.inline_qos = try std.testing.allocator.dupe(u8, &.{});
    wp.acked_by.clearRetainingCapacity();
    wp.pending_sn = null;
    const rp = server.getOrCreatePeer(reader_peer, .{}).?;
    rp.payload = try std.testing.allocator.dupe(u8, &.{ 0x00, 0x03, 0x00, 0x00 });
    rp.inline_qos = try std.testing.allocator.dupe(u8, &.{});
    rp.acked_by.clearRetainingCapacity();
    rp.pending_sn = null;

    // Both clients must first learn each other's participant data.
    server.relayPass(&dummy);
    for (server.pdp_changes.items) |change| server.markAcked(change, reader_peer);
    for (server.pdp_changes.items) |change| server.markAcked(change, writer_peer);
    server.relayPass(&dummy);
    try std.testing.expect(wp.acked_by.contains(reader_peer));
    try std.testing.expect(rp.acked_by.contains(writer_peer));

    // A writer on topic X is only relayed to a client with a reader on X.
    const writer_guid = types.Guid.init(writer_peer, types.EntityId.fromU32(0x00000103));
    const writer = try std.testing.allocator.create(Endpoint);
    writer.* = .{
        .guid = writer_guid,
        .origin = writer_peer,
        .kind = .publications,
        .topic = try std.testing.allocator.dupe(u8, "ddsz/ds"),
        .payload = try std.testing.allocator.dupe(u8, &.{ 0x00, 0x03, 0x00, 0x00 }),
        .inline_qos = &.{},
    };
    try server.endpoints.put(std.testing.allocator, writer_guid, writer);
    server.relayPass(&dummy);
    try std.testing.expect(writer.pending_sn == null);

    const reader_guid = types.Guid.init(reader_peer, types.EntityId.fromU32(0x00000104));
    const reader = try std.testing.allocator.create(Endpoint);
    reader.* = .{
        .guid = reader_guid,
        .origin = reader_peer,
        .kind = .subscriptions,
        .topic = try std.testing.allocator.dupe(u8, "ddsz/ds"),
        .payload = try std.testing.allocator.dupe(u8, &.{ 0x00, 0x03, 0x00, 0x00 }),
        .inline_qos = &.{},
    };
    try server.endpoints.put(std.testing.allocator, reader_guid, reader);
    server.relayPass(&dummy);
    try std.testing.expect(writer.pending_sn != null);
    try std.testing.expect(reader.pending_sn != null);
    const writer_sn = writer.pending_sn.?;
    const relayed = server.findChange(.publications, writer_sn).?;
    try std.testing.expect(relayed.sent.contains(reader_peer));
}
