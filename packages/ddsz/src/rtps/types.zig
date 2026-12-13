//! Core RTPS wire types shared by the message codec, discovery and the
//! reliability layer.

const std = @import("std");
const cdr = @import("../cdr.zig");

pub const Endian = std.builtin.Endian;

/// Identifies this implementation on the wire. The OMG vendor-id registry is
/// authoritative; 0x5a5a ("ZZ") is used here as an unassigned placeholder so
/// packets are easy to spot in captures.
pub const VENDOR_ID: [2]u8 = .{ 0x5a, 0x5a };
pub const PROTOCOL_VERSION: [2]u8 = .{ 2, 3 };

pub const GuidPrefix = struct {
    bytes: [12]u8 = [_]u8{0} ** 12,

    pub const unknown = GuidPrefix{};

    pub fn random() GuidPrefix {
        var bytes: [12]u8 = undefined;
        _ = std.os.linux.getrandom(&bytes, bytes.len, 0);
        bytes[0] = VENDOR_ID[0];
        bytes[1] = VENDOR_ID[1];
        return .{ .bytes = bytes };
    }

    pub fn eql(a: GuidPrefix, b: GuidPrefix) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }

    pub fn order(a: GuidPrefix, b: GuidPrefix) std.math.Order {
        return std.mem.order(u8, &a.bytes, &b.bytes);
    }

    pub fn format(self: GuidPrefix, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.bytes) |b| try writer.print("{x:0>2}", .{b});
    }
};

pub const EntityId = struct {
    key: [3]u8 = .{ 0, 0, 0 },
    kind: u8 = 0,

    pub const unknown = EntityId{};

    pub fn fromU32(v: u32) EntityId {
        return .{
            .key = .{
                @intCast((v >> 24) & 0xff),
                @intCast((v >> 16) & 0xff),
                @intCast((v >> 8) & 0xff),
            },
            .kind = @intCast(v & 0xff),
        };
    }

    pub fn toU32(self: EntityId) u32 {
        return (@as(u32, self.key[0]) << 24) |
            (@as(u32, self.key[1]) << 16) |
            (@as(u32, self.key[2]) << 8) |
            self.kind;
    }

    pub fn eql(a: EntityId, b: EntityId) bool {
        return std.mem.eql(u8, &a.key, &b.key) and a.kind == b.kind;
    }

    pub fn isBuiltin(self: EntityId) bool {
        return (self.kind & 0xc0) == 0xc0;
    }

    pub fn isWriter(self: EntityId) bool {
        return switch (self.kind & 0x0f) {
            0x02, 0x03, 0x08 => true,
            else => false,
        };
    }

    pub fn isReader(self: EntityId) bool {
        return switch (self.kind & 0x0f) {
            0x04, 0x07, 0x09 => true,
            else => false,
        };
    }

    // RTPS 2.5 Table 9.1 entity kinds.
    pub const writer_with_key_user = 0x02;
    pub const writer_no_key_user = 0x03;
    pub const reader_no_key_user = 0x04;
    pub const reader_with_key_user = 0x07;
    pub const writer_group_user = 0x08;
    pub const reader_group_user = 0x09;
    pub const participant_builtin = 0xc1;
    pub const writer_with_key_builtin = 0xc2;
    pub const writer_no_key_builtin = 0xc3;
    pub const reader_no_key_builtin = 0xc4;
    pub const reader_with_key_builtin = 0xc7;

    // Built-in entity ids (RTPS 2.5 section 9.3.1.2 and DDS-RTPS builtin
    // endpoint tables).
    pub const participant = EntityId.fromU32(0x000001c1);
    pub const spdp_writer = EntityId.fromU32(0x000100c2);
    pub const spdp_reader = EntityId.fromU32(0x000100c7);
    pub const participant_message_writer = EntityId.fromU32(0x000200c2);
    pub const participant_message_reader = EntityId.fromU32(0x000200c7);
    /// DDS-Security ParticipantMessageSecure endpoints.
    pub const participant_message_secure_writer = EntityId.fromU32(0xff0200c2);
    pub const participant_message_secure_reader = EntityId.fromU32(0xff0200c7);
    /// DDS-Security ParticipantStatelessMessage endpoints.
    pub const stateless_message_writer = EntityId.fromU32(0x000201c3);
    pub const stateless_message_reader = EntityId.fromU32(0x000201c4);
    pub const sedp_publications_writer = EntityId.fromU32(0x000003c2);
    pub const sedp_publications_reader = EntityId.fromU32(0x000003c7);
    pub const sedp_subscriptions_writer = EntityId.fromU32(0x000004c2);
    pub const sedp_subscriptions_reader = EntityId.fromU32(0x000004c7);
    pub const sedp_topics_writer = EntityId.fromU32(0x000005c2);
    pub const sedp_topics_reader = EntityId.fromU32(0x000005c7);
    /// DDS-Security protected discovery (SEDP) endpoints.
    pub const sedp_publications_secure_writer = EntityId.fromU32(0xff0003c2);
    pub const sedp_publications_secure_reader = EntityId.fromU32(0xff0003c7);
    pub const sedp_subscriptions_secure_writer = EntityId.fromU32(0xff0004c2);
    pub const sedp_subscriptions_secure_reader = EntityId.fromU32(0xff0004c7);
    /// DDS-Security DCPSParticipantsSecure (reliable, protected SPDP).
    pub const spdp_secure_writer = EntityId.fromU32(0xff0101c2);
    pub const spdp_secure_reader = EntityId.fromU32(0xff0101c7);
    /// DDS-Security ParticipantVolatileMessageSecure endpoints.
    pub const volatile_secure_writer = EntityId.fromU32(0xff0202c3);
    pub const volatile_secure_reader = EntityId.fromU32(0xff0202c4);

    /// User entity ids use the low 24 bits of the key and a kind that encodes
    /// whether the endpoint has a key.
    pub fn userWriter(key: u24, with_key: bool) EntityId {
        return .{
            .key = .{
                @intCast((key >> 16) & 0xff),
                @intCast((key >> 8) & 0xff),
                @intCast(key & 0xff),
            },
            .kind = if (with_key) writer_with_key_user else writer_no_key_user,
        };
    }

    pub fn userReader(key: u24, with_key: bool) EntityId {
        return .{
            .key = .{
                @intCast((key >> 16) & 0xff),
                @intCast((key >> 8) & 0xff),
                @intCast(key & 0xff),
            },
            .kind = if (with_key) reader_with_key_user else reader_no_key_user,
        };
    }

    pub fn format(self: EntityId, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{x:0>8}", .{self.toU32()});
    }
};

pub const Guid = struct {
    prefix: GuidPrefix = .{},
    entity: EntityId = .{},

    pub const unknown = Guid{};

    pub fn init(prefix: GuidPrefix, entity: EntityId) Guid {
        return .{ .prefix = prefix, .entity = entity };
    }

    /// Encode as the 16-byte instance handle form (12-byte prefix + entity).
    pub fn toBytes(self: Guid) [16]u8 {
        var out: [16]u8 = undefined;
        @memcpy(out[0..12], &self.prefix.bytes);
        out[12] = self.entity.key[0];
        out[13] = self.entity.key[1];
        out[14] = self.entity.key[2];
        out[15] = self.entity.kind;
        return out;
    }

    /// Decode the 16-byte key hash form (12-byte prefix + entity id).
    pub fn fromBytes(bytes: [16]u8) Guid {
        var prefix: GuidPrefix = undefined;
        @memcpy(&prefix.bytes, bytes[0..12]);
        return .{
            .prefix = prefix,
            .entity = .{ .key = .{ bytes[12], bytes[13], bytes[14] }, .kind = bytes[15] },
        };
    }

    pub fn eql(a: Guid, b: Guid) bool {
        return a.prefix.eql(b.prefix) and a.entity.eql(b.entity);
    }

    pub fn order(a: Guid, b: Guid) std.math.Order {
        const prefix_order = a.prefix.order(b.prefix);
        if (prefix_order != .eq) return prefix_order;
        return std.math.order(a.entity.toU32(), b.entity.toU32());
    }

    pub fn write(self: Guid, enc: *cdr.Encoder) cdr.Error!void {
        try enc.writeRaw(&self.prefix.bytes);
        try enc.writeRaw(&self.entity.key);
        try enc.writeU8(self.entity.kind);
    }

    pub fn read(dec: *cdr.Decoder) cdr.Error!Guid {
        var prefix: GuidPrefix = undefined;
        @memcpy(&prefix.bytes, try dec.readRaw(12));
        var key: [3]u8 = undefined;
        @memcpy(&key, try dec.readRaw(3));
        return .{ .prefix = prefix, .entity = .{ .key = key, .kind = try dec.readU8() } };
    }

    pub fn format(self: Guid, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.prefix.format(writer);
        try writer.writeByte(':');
        try self.entity.format(writer);
    }
};

pub const SequenceNumber = struct {
    high: i32 = 0,
    low: u32 = 0,

    pub const zero = SequenceNumber{};
    pub const max = SequenceNumber{ .high = std.math.maxInt(i32), .low = std.math.maxInt(u32) };

    pub fn fromI64(v: i64) SequenceNumber {
        return .{
            .high = @intCast(@divFloor(v, 0x1_0000_0000)),
            .low = @intCast(@mod(v, 0x1_0000_0000)),
        };
    }

    pub fn toI64(self: SequenceNumber) i64 {
        return (@as(i64, self.high) << 32) + @as(i64, self.low);
    }

    pub fn add(self: SequenceNumber, n: i64) SequenceNumber {
        return fromI64(self.toI64() + n);
    }

    pub fn lessThan(a: SequenceNumber, b: SequenceNumber) bool {
        return a.toI64() < b.toI64();
    }

    pub fn eql(a: SequenceNumber, b: SequenceNumber) bool {
        return a.high == b.high and a.low == b.low;
    }

    pub fn order(a: SequenceNumber, b: SequenceNumber) std.math.Order {
        return std.math.order(a.toI64(), b.toI64());
    }

    pub fn write(self: SequenceNumber, enc: *cdr.Encoder) cdr.Error!void {
        try enc.writeI32(self.high);
        try enc.writeU32(self.low);
    }

    pub fn read(dec: *cdr.Decoder) cdr.Error!SequenceNumber {
        return .{ .high = try dec.readI32(), .low = try dec.readU32() };
    }
};

/// RTPS SampleIdentity: the GUID of the writer that produced a sample and
/// that sample's sequence number. DDS-RPC uses it to correlate replies with
/// requests; the related identity travels in inline QoS as
/// `PID_RELATED_SAMPLE_IDENTITY` (24 bytes: GUID + high/low sequence number).
pub const SampleIdentity = struct {
    writer_guid: Guid = .{},
    sequence_number: SequenceNumber = .{ .high = -1, .low = 0 },

    pub const unknown = SampleIdentity{};

    pub fn eql(a: SampleIdentity, b: SampleIdentity) bool {
        return a.writer_guid.eql(b.writer_guid) and a.sequence_number.eql(b.sequence_number);
    }

    pub fn isUnknown(self: SampleIdentity) bool {
        return self.eql(unknown);
    }

    /// Encode the inline-QoS parameter value in the parameter list's
    /// endianness.
    pub fn encodeValue(self: SampleIdentity, endian: Endian) [24]u8 {
        var out: [24]u8 = undefined;
        @memcpy(out[0..16], &self.writer_guid.toBytes());
        std.mem.writeInt(i32, out[16..20], self.sequence_number.high, endian);
        std.mem.writeInt(u32, out[20..24], self.sequence_number.low, endian);
        return out;
    }

    pub fn decodeValue(bytes: []const u8, endian: Endian) ?SampleIdentity {
        if (bytes.len < 24) return null;
        var guid_bytes: [16]u8 = undefined;
        @memcpy(&guid_bytes, bytes[0..16]);
        return .{
            .writer_guid = Guid.fromBytes(guid_bytes),
            .sequence_number = .{
                .high = std.mem.readInt(i32, bytes[16..20], endian),
                .low = std.mem.readInt(u32, bytes[20..24], endian),
            },
        };
    }

    pub fn format(self: SampleIdentity, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.writer_guid.format(writer);
        try writer.print(":{d}", .{self.sequence_number.toI64()});
    }
};

pub const MAX_BITMAP_WORDS: usize = 32;

/// A parsed SequenceNumberSet / FragmentNumberSet. Fixed capacity keeps the
/// receive path allocation-free; 1024 outstanding bits is far beyond what any
/// production DDS implementation requests in a single ACKNACK.
pub const SequenceNumberSet = struct {
    base: SequenceNumber = .{},
    num_bits: u32 = 0,
    words: [MAX_BITMAP_WORDS]u32 = [_]u32{0} ** MAX_BITMAP_WORDS,
    word_count: u32 = 0,

    pub fn init(base: SequenceNumber) SequenceNumberSet {
        return .{ .base = base };
    }

    pub fn clear(self: *SequenceNumberSet) void {
        self.* = .{ .base = self.base };
    }

    pub fn add(self: *SequenceNumberSet, sn: SequenceNumber) void {
        const delta = sn.toI64() - self.base.toI64();
        if (delta < 0 or delta >= @as(i64, @intCast(MAX_BITMAP_WORDS * 32))) return;
        const bit: u32 = @intCast(delta);
        const word = bit / 32;
        // RTPS bitmaps are MSB-first within each 32-bit word (RTPS 2.5
        // 9.4.2.6): bit 0 is the most significant bit of the first word.
        self.words[word] |= @as(u32, 1) << @intCast(31 - (bit % 32));
        self.word_count = @max(self.word_count, word + 1);
        self.num_bits = @max(self.num_bits, bit + 1);
    }

    pub fn contains(self: *const SequenceNumberSet, sn: SequenceNumber) bool {
        const delta = sn.toI64() - self.base.toI64();
        if (delta < 0 or delta >= @as(i64, @intCast(self.num_bits))) return false;
        const bit: u32 = @intCast(delta);
        return (self.words[bit / 32] & (@as(u32, 1) << @intCast(31 - (bit % 32)))) != 0;
    }

    pub fn isEmpty(self: *const SequenceNumberSet) bool {
        return self.num_bits == 0;
    }

    pub fn write(self: *const SequenceNumberSet, enc: *cdr.Encoder) cdr.Error!void {
        try self.base.write(enc);
        const words_needed = (self.num_bits + 31) / 32;
        try enc.writeU32(self.num_bits);
        var i: u32 = 0;
        while (i < words_needed) : (i += 1) {
            try enc.writeU32(self.words[i]);
        }
    }

    pub fn read(dec: *cdr.Decoder) cdr.Error!SequenceNumberSet {
        var set = SequenceNumberSet{ .base = try SequenceNumber.read(dec) };
        set.num_bits = try dec.readU32();
        const words_needed = (set.num_bits + 31) / 32;
        if (words_needed > MAX_BITMAP_WORDS) return error.Overflow;
        var i: u32 = 0;
        while (i < words_needed) : (i += 1) {
            set.words[i] = try dec.readU32();
        }
        set.word_count = words_needed;
        return set;
    }
};

pub const FragmentNumberSet = struct {
    base: u32 = 0,
    num_bits: u32 = 0,
    words: [MAX_BITMAP_WORDS]u32 = [_]u32{0} ** MAX_BITMAP_WORDS,
    word_count: u32 = 0,

    pub fn add(self: *FragmentNumberSet, frag: u32) void {
        if (frag < self.base) return;
        const bit = frag - self.base;
        if (bit >= MAX_BITMAP_WORDS * 32) return;
        self.words[bit / 32] |= @as(u32, 1) << @intCast(31 - (bit % 32));
        self.word_count = @max(self.word_count, bit / 32 + 1);
        self.num_bits = @max(self.num_bits, bit + 1);
    }

    pub fn contains(self: *const FragmentNumberSet, frag: u32) bool {
        if (frag < self.base) return false;
        const bit = frag - self.base;
        if (bit >= self.num_bits) return false;
        return (self.words[bit / 32] & (@as(u32, 1) << @intCast(31 - (bit % 32)))) != 0;
    }

    pub fn write(self: *const FragmentNumberSet, enc: *cdr.Encoder) cdr.Error!void {
        try enc.writeU32(self.base);
        const words_needed = (self.num_bits + 31) / 32;
        try enc.writeU32(self.num_bits);
        var i: u32 = 0;
        while (i < words_needed) : (i += 1) try enc.writeU32(self.words[i]);
    }

    pub fn read(dec: *cdr.Decoder) cdr.Error!FragmentNumberSet {
        var set = FragmentNumberSet{ .base = try dec.readU32() };
        set.num_bits = try dec.readU32();
        const words_needed = (set.num_bits + 31) / 32;
        if (words_needed > MAX_BITMAP_WORDS) return error.Overflow;
        var i: u32 = 0;
        while (i < words_needed) : (i += 1) set.words[i] = try dec.readU32();
        set.word_count = words_needed;
        return set;
    }
};

/// RTPS Locator_t. Only UDPv4 is used by the default transport; the full
/// 16-byte address is preserved so IPv6 locators received from peers can be
/// recognized and ignored safely.
pub const Locator = struct {
    kind: i32 = 0,
    port: u32 = 0,
    address: [16]u8 = [_]u8{0} ** 16,

    pub const kind_udp_v4: i32 = 1;
    pub const kind_udp_v6: i32 = 2;
    pub const kind_tcp_v4: i32 = 4;
    pub const kind_tcp_v6: i32 = 8;

    pub fn udpV4(ip: [4]u8, port: u16) Locator {
        var address = [_]u8{0} ** 16;
        address[12] = ip[0];
        address[13] = ip[1];
        address[14] = ip[2];
        address[15] = ip[3];
        return .{ .kind = kind_udp_v4, .port = port, .address = address };
    }

    pub fn udpV6(ip: [16]u8, port: u16) Locator {
        return .{ .kind = kind_udp_v6, .port = port, .address = ip };
    }

    pub fn tcpV4(ip: [4]u8, port: u16) Locator {
        var address = [_]u8{0} ** 16;
        address[12] = ip[0];
        address[13] = ip[1];
        address[14] = ip[2];
        address[15] = ip[3];
        return .{ .kind = kind_tcp_v4, .port = port, .address = address };
    }

    pub fn tcpV6(ip: [16]u8, port: u16) Locator {
        return .{ .kind = kind_tcp_v6, .port = port, .address = ip };
    }

    /// FastDDS encodes a TCP locator as `physical | logical << 16` in the
    /// port field (the low 16 bits are the listening port).
    pub fn tcpV4Ports(ip: [4]u8, physical: u16, logical: u16) Locator {
        var locator = tcpV4(ip, physical);
        locator.port = (@as(u32, logical) << 16) | physical;
        return locator;
    }

    pub fn tcpV6Ports(ip: [16]u8, physical: u16, logical: u16) Locator {
        var locator = tcpV6(ip, physical);
        locator.port = (@as(u32, logical) << 16) | physical;
        return locator;
    }

    pub fn physicalPort(self: Locator) u16 {
        return @truncate(self.port);
    }

    pub fn logicalPort(self: Locator) u16 {
        return @truncate(self.port >> 16);
    }

    pub fn ip4(self: Locator) ?[4]u8 {
        if (self.kind != kind_udp_v4) return null;
        return .{ self.address[12], self.address[13], self.address[14], self.address[15] };
    }

    pub fn ip6(self: Locator) ?[16]u8 {
        if (self.kind != kind_udp_v6) return null;
        return self.address;
    }

    /// IPv4 address for either a UDP or TCP locator.
    pub fn ip4Any(self: Locator) ?[4]u8 {
        if (self.kind != kind_udp_v4 and self.kind != kind_tcp_v4) return null;
        return .{ self.address[12], self.address[13], self.address[14], self.address[15] };
    }

    /// IPv6 address for either a UDP or TCP locator.
    pub fn ip6Any(self: Locator) ?[16]u8 {
        if (self.kind != kind_udp_v6 and self.kind != kind_tcp_v6) return null;
        return self.address;
    }

    pub fn isTcp(self: Locator) bool {
        return self.kind == kind_tcp_v4 or self.kind == kind_tcp_v6;
    }

    pub fn isUdp(self: Locator) bool {
        return self.kind == kind_udp_v4 or self.kind == kind_udp_v6;
    }

    pub fn portU16(self: Locator) u16 {
        return @truncate(self.port);
    }

    pub fn eql(a: Locator, b: Locator) bool {
        return a.kind == b.kind and a.port == b.port and std.mem.eql(u8, &a.address, &b.address);
    }

    pub fn write(self: Locator, enc: *cdr.Encoder) cdr.Error!void {
        try enc.writeI32(self.kind);
        try enc.writeU32(self.port);
        try enc.writeRaw(&self.address);
    }

    pub fn read(dec: *cdr.Decoder) cdr.Error!Locator {
        var address: [16]u8 = undefined;
        const kind = try dec.readI32();
        const port = try dec.readU32();
        @memcpy(&address, try dec.readRaw(16));
        return .{ .kind = kind, .port = port, .address = address };
    }

    pub fn format(self: Locator, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.isTcp()) try writer.print("tcp/", .{});
        if (self.ip4Any()) |ip| {
            try writer.print("{d}.{d}.{d}.{d}:{d}", .{ ip[0], ip[1], ip[2], ip[3], self.portU16() });
        } else if (self.ip6Any()) |ip| {
            try writer.print("[", .{});
            var i: usize = 0;
            while (i < 16) : (i += 2) {
                if (i != 0) try writer.print(":", .{});
                try writer.print("{x:0>2}{x:0>2}", .{ ip[i], ip[i + 1] });
            }
            try writer.print("]:{d}", .{self.portU16()});
        } else {
            try writer.print("locator(kind={d},port={d})", .{ self.kind, self.port });
        }
    }
};

/// RTPS Duration_t. `seconds` is signed on the wire; infinite uses the DDS
/// sentinel of 0x7fffffff/0xffffffff.
pub const Duration = struct {
    seconds: i32 = 0,
    fraction: u32 = 0,

    pub const zero = Duration{};
    pub const infinite = Duration{ .seconds = std.math.maxInt(i32), .fraction = std.math.maxInt(u32) };

    pub fn fromNanos(ns: i64) Duration {
        if (ns <= 0) return .{};
        const secs = @divFloor(ns, std.time.ns_per_s);
        const rem = @mod(ns, std.time.ns_per_s);
        const fraction: u64 = @intCast((@as(u64, @intCast(rem)) << 32) / std.time.ns_per_s);
        return .{ .seconds = @intCast(secs), .fraction = @intCast(fraction) };
    }

    pub fn fromMillis(ms: u64) Duration {
        return fromNanos(@intCast(ms * std.time.ns_per_ms));
    }

    pub fn toNanos(self: Duration) i64 {
        if (self.seconds < 0) return 0;
        const secs: i64 = self.seconds;
        return secs * std.time.ns_per_s + (@as(i64, self.fraction) * std.time.ns_per_s >> 32);
    }

    pub fn isInfinite(self: Duration) bool {
        return self.seconds == std.math.maxInt(i32);
    }

    pub fn write(self: Duration, enc: *cdr.Encoder) cdr.Error!void {
        try enc.writeI32(self.seconds);
        try enc.writeU32(self.fraction);
    }

    pub fn read(dec: *cdr.Decoder) cdr.Error!Duration {
        return .{ .seconds = try dec.readI32(), .fraction = try dec.readU32() };
    }
};

/// RTPS Time_t (seconds since the Unix epoch + fraction).
pub const Timestamp = struct {
    seconds: i32 = 0,
    fraction: u32 = 0,

    pub fn now() Timestamp {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.REALTIME, &ts);
        return .{
            .seconds = @intCast(ts.sec),
            .fraction = @intCast((@as(u64, @intCast(ts.nsec)) << 32) / std.time.ns_per_s),
        };
    }

    pub fn order(a: Timestamp, b: Timestamp) std.math.Order {
        if (a.seconds != b.seconds) return std.math.order(a.seconds, b.seconds);
        return std.math.order(a.fraction, b.fraction);
    }

    /// Nanoseconds elapsed from `earlier` to `self`; zero when `self` is not
    /// later than `earlier`.
    pub fn elapsedNanosSince(self: Timestamp, earlier: Timestamp) i64 {
        if (self.order(earlier) == .lt) return 0;
        const seconds: i64 = @as(i64, self.seconds) - @as(i64, earlier.seconds);
        const fraction: i64 = @as(i64, self.fraction) - @as(i64, earlier.fraction);
        return seconds * std.time.ns_per_s + @divTrunc(fraction * std.time.ns_per_s, @as(i64, 1) << 32);
    }

    pub fn write(self: Timestamp, enc: *cdr.Encoder) cdr.Error!void {
        try enc.writeI32(self.seconds);
        try enc.writeU32(self.fraction);
    }

    pub fn read(dec: *cdr.Decoder) cdr.Error!Timestamp {
        return .{ .seconds = try dec.readI32(), .fraction = try dec.readU32() };
    }
};

/// Monotonic nanoseconds, used for leases and timers.
pub fn monotonicNanos() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
}

/// Coarse monotonic time at the kernel tick's granularity (milliseconds).
/// The write path opts into it when sub-millisecond source timestamps are
/// not required. This goes through libc: `std.os.linux.clock_gettime`
/// resolves the vDSO from the auxv that a libc-linked Zig process does not
/// populate, so it degrades to a raw syscall (~126 ns measured) instead of
/// the vDSO's ~8 ns.
pub fn monotonicCoarseNanos() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC_COARSE, &ts);
    return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
}

test "Guid 16-byte key hash round trip" {
    const guid = Guid.init(
        .{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } },
        EntityId.userWriter(7, true),
    );
    var bytes: [16]u8 = undefined;
    @memcpy(bytes[0..12], &guid.prefix.bytes);
    @memcpy(bytes[12..15], &guid.entity.key);
    bytes[15] = guid.entity.kind;
    try std.testing.expect(Guid.fromBytes(bytes).eql(guid));
}

test "SampleIdentity inline QoS value round trip" {
    const identity = SampleIdentity{
        .writer_guid = Guid.init(
            .{ .bytes = .{ 9, 8, 7, 6, 5, 4, 3, 2, 1, 0, 1, 2 } },
            EntityId.userWriter(3, true),
        ),
        .sequence_number = SequenceNumber.fromI64(0x1_0000_0007),
    };
    const little = identity.encodeValue(.little);
    const big = identity.encodeValue(.big);
    try std.testing.expect(identity.eql(SampleIdentity.decodeValue(&little, .little).?));
    try std.testing.expect(identity.eql(SampleIdentity.decodeValue(&big, .big).?));
    // The endianness matters for the sequence number fields.
    try std.testing.expect(!identity.eql(SampleIdentity.decodeValue(&little, .big).?));
    try std.testing.expect(SampleIdentity.unknown.isUnknown());
    try std.testing.expect(!identity.isUnknown());
}

test "EntityId u32 round trip and kinds" {
    const cases = [_]struct { value: u32, kind: u8 }{
        .{ .value = 0x000100c2, .kind = 0xc2 },
        .{ .value = 0x000003c7, .kind = 0xc7 },
        .{ .value = 0x00000000, .kind = 0x00 },
        .{ .value = 0x12345603, .kind = 0x03 },
    };
    for (cases) |case| {
        const id = EntityId.fromU32(case.value);
        try std.testing.expectEqual(case.value, id.toU32());
        try std.testing.expectEqual(case.kind, id.kind);
    }
    try std.testing.expect(EntityId.sedp_publications_writer.isBuiltin());
    try std.testing.expect(EntityId.sedp_publications_writer.isWriter());
    try std.testing.expect(EntityId.sedp_publications_reader.isReader());
    try std.testing.expect(!EntityId.fromU32(0x12345603).isBuiltin());
}

test "SequenceNumber conversion" {
    const cases = [_]i64{ 0, 1, -1, 0x1_0000_0000, -0x1_0000_0001, 0x7fff_ffff_ffff_ffff };
    for (cases) |v| {
        const sn = SequenceNumber.fromI64(v);
        try std.testing.expectEqual(v, sn.toI64());
    }
    const base = SequenceNumber.fromI64(10);
    try std.testing.expect(base.add(5).toI64() == 15);
    try std.testing.expect(base.lessThan(base.add(1)));
}

test "SequenceNumberSet bitmap" {
    var set = SequenceNumberSet.init(SequenceNumber.fromI64(100));
    set.add(SequenceNumber.fromI64(100));
    set.add(SequenceNumber.fromI64(103));
    set.add(SequenceNumber.fromI64(140));
    try std.testing.expect(set.contains(SequenceNumber.fromI64(100)));
    try std.testing.expect(!set.contains(SequenceNumber.fromI64(101)));
    try std.testing.expect(set.contains(SequenceNumber.fromI64(103)));
    try std.testing.expect(set.contains(SequenceNumber.fromI64(140)));
    try std.testing.expect(!set.contains(SequenceNumber.fromI64(141)));
    try std.testing.expect(!set.contains(SequenceNumber.fromI64(99)));

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var enc = cdr.Encoder.init(std.testing.allocator, &buf, .little);
    try set.write(&enc);

    var dec = cdr.Decoder.init(buf.items, .little);
    const parsed = try SequenceNumberSet.read(&dec);
    try std.testing.expect(parsed.base.eql(set.base));
    try std.testing.expectEqual(set.num_bits, parsed.num_bits);
    try std.testing.expect(parsed.contains(SequenceNumber.fromI64(140)));
    try std.testing.expect(!parsed.contains(SequenceNumber.fromI64(141)));
}

test "Locator IPv4 mapping" {
    const loc = Locator.udpV4(.{ 192, 168, 1, 42 }, 7410);
    try std.testing.expectEqualSlices(u8, &.{ 192, 168, 1, 42 }, &loc.ip4().?);
    try std.testing.expectEqual(@as(u16, 7410), loc.portU16());

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var enc = cdr.Encoder.init(std.testing.allocator, &buf, .little);
    try loc.write(&enc);
    var dec = cdr.Decoder.init(buf.items, .little);
    const parsed = try Locator.read(&dec);
    try std.testing.expect(parsed.eql(loc));
}

test "Duration conversions" {
    const d = Duration.fromMillis(1500);
    try std.testing.expectEqual(@as(i32, 1), d.seconds);
    try std.testing.expect(d.toNanos() >= 1_499_999_000 and d.toNanos() <= 1_500_000_000);
    try std.testing.expect(Duration.infinite.isInfinite());
    try std.testing.expect(!Duration.zero.isInfinite());
}

test "Guid CDR round trip" {
    const guid = Guid.init(GuidPrefix.random(), EntityId.sedp_subscriptions_writer);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    var enc = cdr.Encoder.init(std.testing.allocator, &buf, .big);
    try guid.write(&enc);
    var dec = cdr.Decoder.init(buf.items, .big);
    const parsed = try Guid.read(&dec);
    try std.testing.expect(parsed.eql(guid));
}
