//! XCDR2 delimiter and mutable-member bounds, shared by typed/dynamic codecs.
const std = @import("std");
pub const Error = error{ EndOfBuffer, InvalidSubmessage, Overflow };

pub fn beginWrite(enc: anytype, delimited: bool) !?usize {
    if (!delimited) return null;
    try enc.writeDHeader(0);
    return enc.buf.items.len - 4;
}

pub fn endWrite(enc: anytype, header: ?usize) Error!void {
    if (header) |at| {
        const size = enc.buf.items.len - at - 4;
        if (size > std.math.maxInt(u32)) return error.Overflow;
        std.mem.writeInt(u32, enc.buf.items[at..][0..4], @intCast(size), enc.endian);
    }
}

pub const Frame = struct {
    original: []const u8,
    end: ?usize = null,

    pub fn enter(dec: anytype, delimited: bool) !Frame {
        var frame = Frame{ .original = dec.data };
        if (delimited) {
            const length = try dec.readU32();
            if (length > dec.remaining()) return error.EndOfBuffer;
            frame.end = dec.pos + length;
            dec.data = dec.data[0..frame.end.?];
        }
        return frame;
    }

    pub fn finish(self: Frame, dec: anytype) Error!void {
        if (self.end) |end| {
            if (dec.pos != end) return error.InvalidSubmessage;
        }
    }

    pub fn restore(self: Frame, dec: anytype) void {
        dec.data = self.original;
    }
};

pub const Member = struct {
    id: u32,
    must_understand: bool,
    frame: Frame,

    /// LC 5/6/7 reuse the value's first UINT32 as byte/4-byte/8-byte count.
    pub fn enter(dec: anytype) !Member {
        const word = try dec.readU32();
        const lc: u3 = @intCast((word >> 28) & 7);
        var size: usize = undefined;
        switch (lc) {
            0, 1, 2, 3 => size = @as(usize, 1) << lc,
            4 => size = try dec.readU32(),
            5, 6, 7 => {
                const start = dec.pos;
                const count = try dec.readU32();
                const multiplier: usize = if (lc == 5) 1 else if (lc == 6) 4 else 8;
                size = try std.math.add(usize, 4, try std.math.mul(usize, count, multiplier));
                dec.pos = start;
            },
        }
        if (size > dec.remaining()) return error.EndOfBuffer;
        const frame = Frame{ .original = dec.data, .end = dec.pos + size };
        dec.data = dec.data[0..frame.end.?];
        return .{ .id = word & 0x0fffffff, .must_understand = (word & 0x80000000) != 0, .frame = frame };
    }

    pub fn skip(self: Member, dec: anytype) void {
        const end = self.frame.end.?;
        // The next EMHEADER is aligned to four bytes. Some writers include
        // the final member's alignment padding inside the struct DHEADER;
        // canonical writers exclude it. Accept both without crossing the
        // enclosing delimiter or weakening the member's own value bounds.
        const padding = (4 - (end & 3)) & 3;
        dec.pos = if (padding <= self.frame.original.len - end) end + padding else end;
    }
};
