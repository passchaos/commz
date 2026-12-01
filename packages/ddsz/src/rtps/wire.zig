//! RTPS message framing and submessage codecs (RTPS 2.5 chapter 9).
//!
//! The parser is zero-copy: every `Submessage` body is a slice of the received
//! datagram, and typed views (`DataView`, `HeartbeatView`, ...) parse in place.
//! The builder writes into a caller-owned reusable buffer and never allocates
//! per submessage beyond that buffer's growth.

const std = @import("std");
const cdr = @import("../cdr.zig");
const types = @import("types.zig");
const parameter = @import("parameter.zig");

pub const Endian = types.Endian;

pub const MAGIC = "RTPS";
pub const HEADER_SIZE: usize = 20;
pub const SUBMESSAGE_HEADER_SIZE: usize = 4;
const DATA_FIXED_BODY: usize = 20;
pub const MAX_SUBMESSAGE_BODY: usize = std.math.maxInt(u16);

pub const SubmessageKind = enum(u8) {
    pad = 0x01,
    acknack = 0x06,
    heartbeat = 0x07,
    gap = 0x08,
    info_ts = 0x09,
    info_src = 0x0c,
    info_reply_ip4 = 0x0d,
    info_dst = 0x0e,
    info_reply = 0x0f,
    nack_frag = 0x12,
    heartbeat_frag = 0x13,
    data = 0x15,
    data_frag = 0x16,
    sec_body = 0x30,
    sec_prefix = 0x31,
    sec_postfix = 0x32,
    srtps_prefix = 0x33,
    srtps_postfix = 0x34,
    _,

    pub fn fromByte(byte: u8) SubmessageKind {
        return @enumFromInt(byte);
    }
};

pub const Flag = struct {
    pub const endian: u8 = 0x01;
    pub const inline_qos: u8 = 0x02;
    pub const data: u8 = 0x04;
    pub const key: u8 = 0x08;
    pub const final: u8 = 0x02;
    pub const liveliness: u8 = 0x04;
    pub const invalidate: u8 = 0x02;
};

pub const Header = struct {
    version: [2]u8 = types.PROTOCOL_VERSION,
    vendor_id: [2]u8 = types.VENDOR_ID,
    guid_prefix: types.GuidPrefix = .{},

    pub fn parse(data: []const u8) cdr.Error!Header {
        if (data.len < HEADER_SIZE) return error.EndOfBuffer;
        if (!std.mem.eql(u8, data[0..4], MAGIC)) return error.InvalidSubmessage;
        return .{
            .version = .{ data[4], data[5] },
            .vendor_id = .{ data[6], data[7] },
            .guid_prefix = .{ .bytes = data[8..20].* },
        };
    }
};

pub const Submessage = struct {
    kind: SubmessageKind,
    flags: u8,
    endian: Endian,
    /// Body only; excludes the 4-byte submessage header and padding is still
    /// included in the slice (the length field counts padding).
    body: []const u8,
    /// Offset of the submessage header from the start of the datagram.
    offset: usize,

    pub fn hasFlag(self: Submessage, flag: u8) bool {
        return (self.flags & flag) != 0;
    }

    pub fn isData(self: Submessage) bool {
        return self.kind == .data or self.kind == .data_frag;
    }
};

pub const Message = struct {
    header: Header,
    datagram: []const u8,
    pos: usize,

    pub fn parse(datagram: []const u8) cdr.Error!Message {
        const header = try Header.parse(datagram);
        return .{ .header = header, .datagram = datagram, .pos = HEADER_SIZE };
    }

    /// Iterate submessages. Unknown submessage kinds are surfaced (with a body)
    /// so the caller can skip them, which is required for forward
    /// compatibility.
    pub fn next(self: *Message) cdr.Error!?Submessage {
        if (self.pos >= self.datagram.len) return null;
        if (self.pos + SUBMESSAGE_HEADER_SIZE > self.datagram.len) return error.EndOfBuffer;
        const kind_byte = self.datagram[self.pos];
        const flags = self.datagram[self.pos + 1];
        const len = std.mem.readInt(u16, self.datagram[self.pos + 2 ..][0..2], .little);
        const endian: Endian = if ((flags & Flag.endian) != 0) .little else .big;
        const body_start = self.pos + SUBMESSAGE_HEADER_SIZE;
        var body_end: usize = undefined;
        if (len == 0) {
            body_end = self.datagram.len;
        } else {
            body_end = body_start + len;
            if (body_end > self.datagram.len) return error.EndOfBuffer;
        }
        const sub = Submessage{
            .kind = SubmessageKind.fromByte(kind_byte),
            .flags = flags,
            .endian = endian,
            .body = self.datagram[body_start..body_end],
            .offset = self.pos,
        };
        self.pos = body_end;
        return sub;
    }
};

fn readEntityId(dec: *cdr.Decoder) cdr.Error!types.EntityId {
    var key: [3]u8 = undefined;
    @memcpy(&key, try dec.readRaw(3));
    return .{ .key = key, .kind = try dec.readU8() };
}

fn writeEntityId(enc: *cdr.Encoder, id: types.EntityId) cdr.Error!void {
    try enc.writeRaw(&id.key);
    try enc.writeU8(id.kind);
}

pub const DataView = struct {
    flags: u8,
    endian: Endian,
    reader_id: types.EntityId,
    writer_id: types.EntityId,
    sn: types.SequenceNumber,
    inline_qos: ?[]const u8,
    payload: []const u8,

    pub fn parse(sub: Submessage) cdr.Error!DataView {
        if (sub.kind != .data) return error.InvalidSubmessage;
        var dec = cdr.Decoder.init(sub.body, sub.endian);
        _ = try dec.readU16(); // extraFlags
        const octets_to_inline_qos = try dec.readU16();
        const reader_id = try readEntityId(&dec);
        const writer_id = try readEntityId(&dec);
        const sn = try types.SequenceNumber.read(&dec);
        if (octets_to_inline_qos < 16) return error.InvalidSubmessage;
        const extra = octets_to_inline_qos - 16;
        _ = try dec.readRaw(extra);
        const inline_qos: ?[]const u8 = if ((sub.flags & Flag.inline_qos) != 0) blk: {
            const start = dec.pos;
            const end = try parameter.findEnd(sub.body[start..], sub.endian);
            dec.pos = start + end;
            break :blk sub.body[start..dec.pos];
        } else null;
        return .{
            .flags = sub.flags,
            .endian = sub.endian,
            .reader_id = reader_id,
            .writer_id = writer_id,
            .sn = sn,
            .inline_qos = inline_qos,
            .payload = sub.body[dec.pos..],
        };
    }

    pub fn hasData(self: DataView) bool {
        return (self.flags & Flag.data) != 0;
    }

    pub fn hasKey(self: DataView) bool {
        return (self.flags & Flag.key) != 0;
    }
};

pub const DataFragView = struct {
    flags: u8,
    /// Bit 2 is the key flag for DATA_FRAG (there is no data flag).
    key: bool,
    endian: Endian,
    reader_id: types.EntityId,
    writer_id: types.EntityId,
    sn: types.SequenceNumber,
    fragment_start: u32,
    fragments_in_submessage: u16,
    fragment_size: u16,
    sample_size: u32,
    inline_qos: ?[]const u8,
    payload: []const u8,

    pub fn parse(sub: Submessage) cdr.Error!DataFragView {
        if (sub.kind != .data_frag) return error.InvalidSubmessage;
        var dec = cdr.Decoder.init(sub.body, sub.endian);
        _ = try dec.readU16(); // extraFlags
        const octets_to_inline_qos = try dec.readU16();
        const reader_id = try readEntityId(&dec);
        const writer_id = try readEntityId(&dec);
        const sn = try types.SequenceNumber.read(&dec);
        const fragment_start = try dec.readU32();
        const fragments_in_submessage = try dec.readU16();
        const fragment_size = try dec.readU16();
        const sample_size = try dec.readU32();
        if (octets_to_inline_qos < 28) return error.InvalidSubmessage;
        _ = try dec.readRaw(octets_to_inline_qos - 28);
        const inline_qos: ?[]const u8 = if ((sub.flags & Flag.inline_qos) != 0) blk: {
            const start = dec.pos;
            const end = try parameter.findEnd(sub.body[start..], sub.endian);
            dec.pos = start + end;
            break :blk sub.body[start..dec.pos];
        } else null;
        return .{
            .flags = sub.flags,
            .key = (sub.flags & Flag.data) != 0,
            .endian = sub.endian,
            .reader_id = reader_id,
            .writer_id = writer_id,
            .sn = sn,
            .fragment_start = fragment_start,
            .fragments_in_submessage = fragments_in_submessage,
            .fragment_size = fragment_size,
            .sample_size = sample_size,
            .inline_qos = inline_qos,
            .payload = sub.body[dec.pos..],
        };
    }
};

pub const HeartbeatView = struct {
    reader_id: types.EntityId,
    writer_id: types.EntityId,
    first_sn: types.SequenceNumber,
    last_sn: types.SequenceNumber,
    count: i32,
    /// L flag: the writer is asserting manual-by-topic liveliness.
    liveliness: bool = false,

    pub fn parse(sub: Submessage) cdr.Error!HeartbeatView {
        if (sub.kind != .heartbeat) return error.InvalidSubmessage;
        var dec = cdr.Decoder.init(sub.body, sub.endian);
        return .{
            .reader_id = try readEntityId(&dec),
            .writer_id = try readEntityId(&dec),
            .first_sn = try types.SequenceNumber.read(&dec),
            .last_sn = try types.SequenceNumber.read(&dec),
            .count = try dec.readI32(),
            .liveliness = (sub.flags & Flag.liveliness) != 0,
        };
    }
};

pub const AckNackView = struct {
    reader_id: types.EntityId,
    writer_id: types.EntityId,
    sn_set: types.SequenceNumberSet,
    count: i32,

    pub fn parse(sub: Submessage) cdr.Error!AckNackView {
        if (sub.kind != .acknack) return error.InvalidSubmessage;
        var dec = cdr.Decoder.init(sub.body, sub.endian);
        return .{
            .reader_id = try readEntityId(&dec),
            .writer_id = try readEntityId(&dec),
            .sn_set = try types.SequenceNumberSet.read(&dec),
            .count = try dec.readI32(),
        };
    }
};

pub const GapView = struct {
    reader_id: types.EntityId,
    writer_id: types.EntityId,
    gap_start: types.SequenceNumber,
    gap_list: types.SequenceNumberSet,

    pub fn parse(sub: Submessage) cdr.Error!GapView {
        if (sub.kind != .gap) return error.InvalidSubmessage;
        var dec = cdr.Decoder.init(sub.body, sub.endian);
        return .{
            .reader_id = try readEntityId(&dec),
            .writer_id = try readEntityId(&dec),
            .gap_start = try types.SequenceNumber.read(&dec),
            .gap_list = try types.SequenceNumberSet.read(&dec),
        };
    }
};

pub const InfoTimestampView = struct {
    invalidate: bool,
    timestamp: ?types.Timestamp,

    pub fn parse(sub: Submessage) cdr.Error!InfoTimestampView {
        if (sub.kind != .info_ts) return error.InvalidSubmessage;
        const invalidate = (sub.flags & Flag.invalidate) != 0;
        if (invalidate) return .{ .invalidate = true, .timestamp = null };
        var dec = cdr.Decoder.init(sub.body, sub.endian);
        return .{ .invalidate = false, .timestamp = try types.Timestamp.read(&dec) };
    }
};

pub const InfoDstView = struct {
    guid_prefix: types.GuidPrefix,

    pub fn parse(sub: Submessage) cdr.Error!InfoDstView {
        if (sub.kind != .info_dst) return error.InvalidSubmessage;
        if (sub.body.len < 12) return error.EndOfBuffer;
        return .{ .guid_prefix = .{ .bytes = sub.body[0..12].* } };
    }
};

pub const InfoSrcView = struct {
    vendor_id: [2]u8,
    guid_prefix: types.GuidPrefix,

    pub fn parse(sub: Submessage) cdr.Error!InfoSrcView {
        if (sub.kind != .info_src) return error.InvalidSubmessage;
        if (sub.body.len < 20) return error.EndOfBuffer;
        return .{
            .vendor_id = .{ sub.body[6], sub.body[7] },
            .guid_prefix = .{ .bytes = sub.body[8..20].* },
        };
    }
};

pub const HeartbeatFragView = struct {
    reader_id: types.EntityId,
    writer_id: types.EntityId,
    sn: types.SequenceNumber,
    last_fragment_num: u32,
    count: i32,

    pub fn parse(sub: Submessage) cdr.Error!HeartbeatFragView {
        if (sub.kind != .heartbeat_frag) return error.InvalidSubmessage;
        var dec = cdr.Decoder.init(sub.body, sub.endian);
        return .{
            .reader_id = try readEntityId(&dec),
            .writer_id = try readEntityId(&dec),
            .sn = try types.SequenceNumber.read(&dec),
            .last_fragment_num = try dec.readU32(),
            .count = try dec.readI32(),
        };
    }
};

pub const NackFragView = struct {
    reader_id: types.EntityId,
    writer_id: types.EntityId,
    sn: types.SequenceNumber,
    fragment_set: types.FragmentNumberSet,
    count: i32,

    pub fn parse(sub: Submessage) cdr.Error!NackFragView {
        if (sub.kind != .nack_frag) return error.InvalidSubmessage;
        var dec = cdr.Decoder.init(sub.body, sub.endian);
        return .{
            .reader_id = try readEntityId(&dec),
            .writer_id = try readEntityId(&dec),
            .sn = try types.SequenceNumber.read(&dec),
            .fragment_set = try types.FragmentNumberSet.read(&dec),
            .count = try dec.readI32(),
        };
    }
};

pub const Builder = struct {
    gpa: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    endian: Endian,

    pub fn init(
        gpa: std.mem.Allocator,
        buf: *std.ArrayList(u8),
        guid_prefix: types.GuidPrefix,
        endian: Endian,
    ) cdr.Error!Builder {
        buf.clearRetainingCapacity();
        try buf.appendSlice(gpa, MAGIC);
        try buf.appendSlice(gpa, &types.PROTOCOL_VERSION);
        try buf.appendSlice(gpa, &types.VENDOR_ID);
        try buf.appendSlice(gpa, &guid_prefix.bytes);
        return .{ .gpa = gpa, .buf = buf, .endian = endian };
    }

    /// Start an empty message body without the RTPS header. Used to serialize
    /// a standalone submessage (for example before DDS-Security submessage
    /// protection wraps it).
    pub fn initSubmessages(
        gpa: std.mem.Allocator,
        buf: *std.ArrayList(u8),
        endian: Endian,
    ) cdr.Error!Builder {
        buf.clearRetainingCapacity();
        return .{ .gpa = gpa, .buf = buf, .endian = endian };
    }

    pub fn messageLength(self: *const Builder) usize {
        return self.buf.items.len;
    }

    pub const Handle = struct {
        start: usize,
        body_start: usize,
        kind: SubmessageKind,
        flags: u8,
    };

    fn beginSubmessage(self: *Builder, kind: SubmessageKind, flags: u8) cdr.Error!Handle {
        const start = self.buf.items.len;
        try self.buf.appendNTimes(self.gpa, 0, SUBMESSAGE_HEADER_SIZE);
        return .{
            .start = start,
            .body_start = start + SUBMESSAGE_HEADER_SIZE,
            .kind = kind,
            .flags = flags,
        };
    }

    fn endSubmessage(self: *Builder, handle: Handle) cdr.Error!void {
        const body_len = self.buf.items.len - handle.body_start;
        const padded = std.mem.alignForward(usize, body_len, 4);
        try self.buf.appendNTimes(self.gpa, 0, padded - body_len);
        try self.finishSubmessage(handle, padded);
    }

    /// Write the submessage header and length for a body that is partly
    /// supplied by scatter/gather buffers. `body_len` is the full body size,
    /// including bytes the caller will send separately.
    fn finishSubmessage(self: *Builder, handle: Handle, body_len: usize) cdr.Error!void {
        if (body_len > MAX_SUBMESSAGE_BODY) return error.Overflow;
        self.buf.items[handle.start] = @intFromEnum(handle.kind);
        self.buf.items[handle.start + 1] = handle.flags;
        std.mem.writeInt(u16, self.buf.items[handle.start + 2 ..][0..2], @intCast(body_len), self.endian);
    }

    fn flagsWithEndian(self: *const Builder, extra: u8) u8 {
        return (if (self.endian == .little) Flag.endian else 0) | extra;
    }

    pub fn addInfoTimestamp(self: *Builder, timestamp: types.Timestamp) cdr.Error!void {
        const h = try self.beginSubmessage(.info_ts, self.flagsWithEndian(0));
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try timestamp.write(&enc);
        try self.endSubmessage(h);
    }

    pub fn addInfoTimestampInvalidate(self: *Builder) cdr.Error!void {
        const flags = self.flagsWithEndian(Flag.invalidate);
        const h = try self.beginSubmessage(.info_ts, flags);
        try self.endSubmessage(h);
    }

    pub fn addInfoDst(self: *Builder, prefix: types.GuidPrefix) cdr.Error!void {
        const flags = self.flagsWithEndian(0);
        const h = try self.beginSubmessage(.info_dst, flags);
        try self.buf.appendSlice(self.gpa, &prefix.bytes);
        try self.endSubmessage(h);
    }

    pub fn addInfoSrc(self: *Builder, vendor_id: [2]u8, prefix: types.GuidPrefix) cdr.Error!void {
        const flags = self.flagsWithEndian(0);
        const h = try self.beginSubmessage(.info_src, flags);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try enc.writeU32(0);
        try enc.writeRaw(&types.PROTOCOL_VERSION);
        try enc.writeRaw(&vendor_id);
        try enc.writeRaw(&prefix.bytes);
        try self.endSubmessage(h);
    }

    pub fn addData(
        self: *Builder,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        inline_qos: ?[]const u8,
        payload: []const u8,
        key: bool,
    ) cdr.Error!void {
        var flags = self.flagsWithEndian(if (key) Flag.key else Flag.data);
        if (inline_qos != null) flags |= Flag.inline_qos;
        const h = try self.beginSubmessage(.data, flags);
        // The fixed DATA body is naturally aligned and every field has a
        // constant offset, so write it directly instead of going through a
        // CDR encoder with per-field alignment checks. DATA dominates the
        // send path.
        const qos_len = if (inline_qos) |qos| qos.len else 0;
        try self.buf.ensureUnusedCapacity(self.gpa, DATA_FIXED_BODY + qos_len + payload.len);
        const body_start = self.buf.items.len;
        self.buf.items.len = body_start + DATA_FIXED_BODY;
        const body = self.buf.items[body_start..][0..DATA_FIXED_BODY];
        std.mem.writeInt(u16, body[0..2], 0, self.endian); // extraFlags
        std.mem.writeInt(u16, body[2..4], 16, self.endian); // octetsToInlineQos
        @memcpy(body[4..7], &reader_id.key);
        body[7] = reader_id.kind;
        @memcpy(body[8..11], &writer_id.key);
        body[11] = writer_id.kind;
        std.mem.writeInt(i32, body[12..16], sn.high, self.endian);
        std.mem.writeInt(u32, body[16..20], sn.low, self.endian);
        if (inline_qos) |qos| self.buf.appendSliceAssumeCapacity(qos);
        self.buf.appendSliceAssumeCapacity(payload);
        try self.endSubmessage(h);
    }

    /// A control DATA (dispose/unregister) carries neither the data nor the
    /// key flag and no payload: the instance handle and status travel in the
    /// inline QoS. FastDDS drops a D-flagged DATA with a zero-length payload,
    /// so control samples must use this form to interoperate.
    pub fn addDataControl(
        self: *Builder,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        inline_qos: ?[]const u8,
    ) cdr.Error!void {
        var flags = self.flagsWithEndian(0);
        if (inline_qos != null) flags |= Flag.inline_qos;
        const h = try self.beginSubmessage(.data, flags);
        const qos_len = if (inline_qos) |qos| qos.len else 0;
        try self.buf.ensureUnusedCapacity(self.gpa, DATA_FIXED_BODY + qos_len);
        const body_start = self.buf.items.len;
        self.buf.items.len = body_start + DATA_FIXED_BODY;
        const body = self.buf.items[body_start..][0..DATA_FIXED_BODY];
        std.mem.writeInt(u16, body[0..2], 0, self.endian); // extraFlags
        std.mem.writeInt(u16, body[2..4], 16, self.endian); // octetsToInlineQos
        @memcpy(body[4..7], &reader_id.key);
        body[7] = reader_id.kind;
        @memcpy(body[8..11], &writer_id.key);
        body[11] = writer_id.kind;
        std.mem.writeInt(i32, body[12..16], sn.high, self.endian);
        std.mem.writeInt(u32, body[16..20], sn.low, self.endian);
        if (inline_qos) |qos| self.buf.appendSliceAssumeCapacity(qos);
        try self.endSubmessage(h);
    }

    pub fn addDataFrag(
        self: *Builder,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        fragment_start: u32,
        fragments_in_submessage: u16,
        fragment_size: u16,
        sample_size: u32,
        inline_qos: ?[]const u8,
        payload: []const u8,
    ) cdr.Error!void {
        // DATA_FRAG has no data flag: bit 2 is the key flag, and a data
        // fragment simply leaves it clear (RTPS 2.5 §9.6.3.4). Setting the
        // DATA data-flag here makes FastDDS/CycloneDDS treat every fragment
        // as a key-only fragment and drop the payload.
        var flags = self.flagsWithEndian(0);
        if (inline_qos != null) flags |= Flag.inline_qos;
        const h = try self.beginSubmessage(.data_frag, flags);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try enc.writeU16(0);
        try enc.writeU16(28);
        try writeEntityId(&enc, reader_id);
        try writeEntityId(&enc, writer_id);
        try sn.write(&enc);
        try enc.writeU32(fragment_start);
        try enc.writeU16(fragments_in_submessage);
        try enc.writeU16(fragment_size);
        try enc.writeU32(sample_size);
        if (inline_qos) |qos| try self.buf.appendSlice(self.gpa, qos);
        try self.buf.appendSlice(self.gpa, payload);
        try self.endSubmessage(h);
    }

    pub const DataFragHeader = struct {
        /// Zero bytes the caller must send after the payload to keep the
        /// submessage 4-byte aligned.
        padding: u8,
    };

    /// Write a DATA_FRAG submessage whose payload travels in a separate
    /// scatter/gather buffer. The framing is identical to `addDataFrag`: the
    /// caller sends the payload and `padding` zero bytes after this header.
    pub fn addDataFragHeader(
        self: *Builder,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        fragment_start: u32,
        fragments_in_submessage: u16,
        fragment_size: u16,
        sample_size: u32,
        inline_qos: ?[]const u8,
        payload_len: usize,
    ) cdr.Error!DataFragHeader {
        var flags = self.flagsWithEndian(0);
        if (inline_qos != null) flags |= Flag.inline_qos;
        const h = try self.beginSubmessage(.data_frag, flags);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try enc.writeU16(0);
        try enc.writeU16(28);
        try writeEntityId(&enc, reader_id);
        try writeEntityId(&enc, writer_id);
        try sn.write(&enc);
        try enc.writeU32(fragment_start);
        try enc.writeU16(fragments_in_submessage);
        try enc.writeU16(fragment_size);
        try enc.writeU32(sample_size);
        if (inline_qos) |qos| try self.buf.appendSlice(self.gpa, qos);
        const body_len = self.buf.items.len - h.body_start + payload_len;
        const padded = std.mem.alignForward(usize, body_len, 4);
        try self.finishSubmessage(h, padded);
        return .{ .padding = @intCast(padded - body_len) };
    }

    pub fn addHeartbeat(
        self: *Builder,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        first_sn: types.SequenceNumber,
        last_sn: types.SequenceNumber,
        count: i32,
        final: bool,
        liveliness: bool,
    ) cdr.Error!void {
        var flags = self.flagsWithEndian(0);
        if (final) flags |= Flag.final;
        if (liveliness) flags |= Flag.liveliness;
        const h = try self.beginSubmessage(.heartbeat, flags);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try writeEntityId(&enc, reader_id);
        try writeEntityId(&enc, writer_id);
        try first_sn.write(&enc);
        try last_sn.write(&enc);
        try enc.writeI32(count);
        try self.endSubmessage(h);
    }

    pub fn addAckNack(
        self: *Builder,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        set: *const types.SequenceNumberSet,
        count: i32,
        final: bool,
    ) cdr.Error!void {
        var flags = self.flagsWithEndian(0);
        if (final) flags |= Flag.final;
        const h = try self.beginSubmessage(.acknack, flags);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try writeEntityId(&enc, reader_id);
        try writeEntityId(&enc, writer_id);
        try set.write(&enc);
        try enc.writeI32(count);
        try self.endSubmessage(h);
    }

    pub fn addGap(
        self: *Builder,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        gap_start: types.SequenceNumber,
        gap_list: *const types.SequenceNumberSet,
    ) cdr.Error!void {
        const flags = self.flagsWithEndian(0);
        const h = try self.beginSubmessage(.gap, flags);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try writeEntityId(&enc, reader_id);
        try writeEntityId(&enc, writer_id);
        try gap_start.write(&enc);
        try gap_list.write(&enc);
        try self.endSubmessage(h);
    }

    pub fn addHeartbeatFrag(
        self: *Builder,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        last_fragment_num: u32,
        count: i32,
    ) cdr.Error!void {
        const flags = self.flagsWithEndian(0);
        const h = try self.beginSubmessage(.heartbeat_frag, flags);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try writeEntityId(&enc, reader_id);
        try writeEntityId(&enc, writer_id);
        try sn.write(&enc);
        try enc.writeU32(last_fragment_num);
        try enc.writeI32(count);
        try self.endSubmessage(h);
    }

    pub fn addNackFrag(
        self: *Builder,
        reader_id: types.EntityId,
        writer_id: types.EntityId,
        sn: types.SequenceNumber,
        set: *const types.FragmentNumberSet,
        count: i32,
    ) cdr.Error!void {
        const flags = self.flagsWithEndian(0);
        const h = try self.beginSubmessage(.nack_frag, flags);
        var enc = cdr.Encoder.init(self.gpa, self.buf, self.endian);
        try writeEntityId(&enc, reader_id);
        try writeEntityId(&enc, writer_id);
        try sn.write(&enc);
        try set.write(&enc);
        try enc.writeI32(count);
        try self.endSubmessage(h);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "RTPS message header and submessage round trip" {
    const prefix = types.GuidPrefix.random();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var builder = try Builder.init(testing.allocator, &buf, prefix, .little);
    try builder.addInfoTimestamp(.{ .seconds = 123, .fraction = 456 });
    try builder.addInfoDst(types.GuidPrefix{ .bytes = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 } });
    try builder.addData(
        types.EntityId.unknown,
        types.EntityId.sedp_publications_writer,
        types.SequenceNumber.fromI64(7),
        null,
        &.{ 0x00, 0x01, 0x00, 0x00, 0xde, 0xad, 0xbe, 0xef },
        false,
    );

    var msg = try Message.parse(buf.items);
    try testing.expect(msg.header.guid_prefix.eql(prefix));

    const ts_sub = (try msg.next()).?;
    try testing.expectEqual(SubmessageKind.info_ts, ts_sub.kind);
    const ts = try InfoTimestampView.parse(ts_sub);
    try testing.expectEqual(@as(i32, 123), ts.timestamp.?.seconds);

    const dst_sub = (try msg.next()).?;
    try testing.expectEqual(SubmessageKind.info_dst, dst_sub.kind);
    const dst = try InfoDstView.parse(dst_sub);
    try testing.expectEqual(@as(u8, 4), dst.guid_prefix.bytes[3]);

    const data_sub = (try msg.next()).?;
    try testing.expectEqual(SubmessageKind.data, data_sub.kind);
    const data = try DataView.parse(data_sub);
    try testing.expect(data.reader_id.eql(types.EntityId.unknown));
    try testing.expect(data.writer_id.eql(types.EntityId.sedp_publications_writer));
    try testing.expectEqual(@as(i64, 7), data.sn.toI64());
    try testing.expect(data.inline_qos == null);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x01, 0x00, 0x00, 0xde, 0xad, 0xbe, 0xef }, data.payload[0..8]);

    try testing.expect((try msg.next()) == null);
}

test "DATA with inline QoS" {
    var qos_buf: std.ArrayList(u8) = .empty;
    defer qos_buf.deinit(testing.allocator);
    var qb = parameter.Builder.init(testing.allocator, &qos_buf, .little);
    try qb.addRaw(parameter.PID_STATUS_INFO, &parameter.statusInfoBytes(3));
    try qb.addSentinel();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var builder = try Builder.init(testing.allocator, &buf, types.GuidPrefix.random(), .little);
    try builder.addData(
        types.EntityId.unknown,
        types.EntityId.fromU32(0x00000103),
        types.SequenceNumber.fromI64(1),
        qos_buf.items,
        &.{ 0, 1, 0, 0, 1, 2, 3, 4 },
        false,
    );

    var msg = try Message.parse(buf.items);
    const sub = (try msg.next()).?;
    const data = try DataView.parse(sub);
    try testing.expect(data.inline_qos != null);
    const status = (try parameter.find(data.inline_qos.?, .little, parameter.PID_STATUS_INFO)).?;
    try testing.expectEqual(@as(u32, 3), parameter.readStatusInfo(status));
    try testing.expectEqualSlices(u8, &.{ 0, 1, 0, 0, 1, 2, 3, 4 }, data.payload[0..8]);
}

test "HEARTBEAT, ACKNACK, GAP round trip" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var builder = try Builder.init(testing.allocator, &buf, types.GuidPrefix.random(), .little);
    try builder.addHeartbeat(
        types.EntityId.sedp_publications_reader,
        types.EntityId.sedp_publications_writer,
        types.SequenceNumber.fromI64(1),
        types.SequenceNumber.fromI64(10),
        3,
        true,
        false,
    );
    var set = types.SequenceNumberSet.init(types.SequenceNumber.fromI64(2));
    set.add(types.SequenceNumber.fromI64(2));
    set.add(types.SequenceNumber.fromI64(5));
    try builder.addAckNack(
        types.EntityId.sedp_publications_reader,
        types.EntityId.sedp_publications_writer,
        &set,
        4,
        false,
    );
    try builder.addGap(
        types.EntityId.sedp_publications_reader,
        types.EntityId.sedp_publications_writer,
        types.SequenceNumber.fromI64(11),
        &set,
    );

    var msg = try Message.parse(buf.items);
    const hb = try HeartbeatView.parse((try msg.next()).?);
    try testing.expectEqual(@as(i64, 10), hb.last_sn.toI64());
    try testing.expectEqual(@as(i32, 3), hb.count);

    const an = try AckNackView.parse((try msg.next()).?);
    try testing.expect(an.sn_set.contains(types.SequenceNumber.fromI64(5)));
    try testing.expect(!an.sn_set.contains(types.SequenceNumber.fromI64(3)));
    try testing.expectEqual(@as(i32, 4), an.count);

    const gap = try GapView.parse((try msg.next()).?);
    try testing.expectEqual(@as(i64, 11), gap.gap_start.toI64());
    try testing.expect((try msg.next()) == null);
}

test "DATA_FRAG round trip" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var builder = try Builder.init(testing.allocator, &buf, types.GuidPrefix.random(), .little);
    try builder.addDataFrag(
        types.EntityId.unknown,
        types.EntityId.fromU32(0x00000203),
        types.SequenceNumber.fromI64(9),
        2,
        3,
        1024,
        5000,
        null,
        "fragment-bytes",
    );

    var msg = try Message.parse(buf.items);
    const frag = try DataFragView.parse((try msg.next()).?);
    try testing.expectEqual(@as(u32, 2), frag.fragment_start);
    try testing.expectEqual(@as(u16, 3), frag.fragments_in_submessage);
    try testing.expectEqual(@as(u16, 1024), frag.fragment_size);
    try testing.expectEqual(@as(u32, 5000), frag.sample_size);
    try testing.expectEqualStrings("fragment-bytes", frag.payload[0..14]);
    // DATA_FRAG has no data flag: bit 2 is the key flag and must stay clear
    // for data fragments, or FastDDS/CycloneDDS drop the payload.
    try testing.expect(!frag.key);
    try testing.expectEqual(@as(u8, 0), frag.flags & Flag.data);
}

test "DATA_FRAG header with scatter/gather payload matches the copied framing" {
    const payloads = [_][]const u8{ "x", "xy", "xyz", "xyzw", "0123456789" };
    const qos = [_]u8{ 0x50, 0x00, 0x04, 0x00, 1, 2, 3, 4 };
    for (payloads) |payload| {
        for ([_]?[]const u8{ null, &qos }) |inline_qos| {
            var copied: std.ArrayList(u8) = .empty;
            defer copied.deinit(testing.allocator);
            var header: std.ArrayList(u8) = .empty;
            defer header.deinit(testing.allocator);
            var copy_builder = try Builder.initSubmessages(testing.allocator, &copied, .little);
            try copy_builder.addDataFrag(
                types.EntityId.unknown,
                types.EntityId.fromU32(0x00000203),
                types.SequenceNumber.fromI64(9),
                2,
                1,
                31000,
                65536,
                inline_qos,
                payload,
            );
            var header_builder = try Builder.initSubmessages(testing.allocator, &header, .little);
            const layout = try header_builder.addDataFragHeader(
                types.EntityId.unknown,
                types.EntityId.fromU32(0x00000203),
                types.SequenceNumber.fromI64(9),
                2,
                1,
                31000,
                65536,
                inline_qos,
                payload.len,
            );
            try header.appendSlice(testing.allocator, payload);
            try header.appendNTimes(testing.allocator, 0, layout.padding);
            try testing.expectEqualSlices(u8, copied.items, header.items);
        }
    }
}

test "unknown submessage is skipped" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var builder = try Builder.init(testing.allocator, &buf, types.GuidPrefix.random(), .little);
    try builder.addInfoTimestamp(.{ .seconds = 1 });
    // Append an unknown submessage with a 4-byte body.
    try buf.appendSlice(testing.allocator, &.{ 0x7f, 0x00, 0x04, 0x00, 1, 2, 3, 4 });
    try builder.addInfoTimestamp(.{ .seconds = 2 });

    var msg = try Message.parse(buf.items);
    try testing.expectEqual(SubmessageKind.info_ts, (try msg.next()).?.kind);
    const unknown = (try msg.next()).?;
    try testing.expectEqual(@as(u8, 0x7f), @intFromEnum(unknown.kind));
    const last = try InfoTimestampView.parse((try msg.next()).?);
    try testing.expectEqual(@as(i32, 2), last.timestamp.?.seconds);
}

test "truncated submessage is rejected" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    _ = try Builder.init(testing.allocator, &buf, types.GuidPrefix.random(), .little);
    try buf.appendSlice(testing.allocator, &.{ 0x15, 0x01, 0xff, 0xff });
    var msg = try Message.parse(buf.items);
    try testing.expectError(error.EndOfBuffer, msg.next());
}

test "fuzz: random RTPS datagrams do not panic" {
    var prng = std.Random.DefaultPrng.init(0x12345678);
    const random = prng.random();
    var buf: [2048]u8 = undefined;
    var iter: usize = 0;
    while (iter < 5000) : (iter += 1) {
        const len = random.intRangeAtMost(usize, 20, buf.len);
        @memcpy(buf[0..4], MAGIC);
        buf[4] = 2;
        buf[5] = 3;
        buf[6] = types.VENDOR_ID[0];
        buf[7] = types.VENDOR_ID[1];
        random.bytes(buf[8..len]);
        var msg = Message.parse(buf[0..len]) catch continue;
        while (msg.next() catch break) |sub| {
            switch (sub.kind) {
                .data => _ = DataView.parse(sub) catch {},
                .data_frag => _ = DataFragView.parse(sub) catch {},
                .heartbeat => _ = HeartbeatView.parse(sub) catch {},
                .acknack => _ = AckNackView.parse(sub) catch {},
                .gap => _ = GapView.parse(sub) catch {},
                .info_ts => _ = InfoTimestampView.parse(sub) catch {},
                .info_dst => _ = InfoDstView.parse(sub) catch {},
                .info_src => _ = InfoSrcView.parse(sub) catch {},
                .heartbeat_frag => _ = HeartbeatFragView.parse(sub) catch {},
                .nack_frag => _ = NackFragView.parse(sub) catch {},
                else => {},
            }
        }
    }
}
