//! Bounded XCDR2 TypeObject wire cursor and writer.
const std = @import("std");
const xt = @import("../xtypes.zig");

pub const Error = error{ InvalidTypeObject, MissingMapping, UnsupportedType, BufferTooSmall };
pub const Result = struct {
    bytes: [16384]u8 = undefined,
    len: usize = 0,
    pub fn slice(self: *const Result) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Reference = struct { id: xt.TypeIdRef, hash_offset: usize };
pub const References = struct {
    items: [128]Reference = undefined,
    count: usize = 0,
    type_name: []const u8 = "",
};

pub const Cursor = struct {
    data: []const u8,
    pos: usize = 0,
    end: usize,
    canonical: ?[]u8 = null,
    references: ?*References = null,
    pub fn alignTo(self: *Cursor, alignment: usize) Error!void {
        const next = std.mem.alignForward(usize, self.pos, alignment);
        if (next > self.end) return error.InvalidTypeObject;
        if (self.canonical) |copy| @memset(copy[self.pos..next], 0);
        self.pos = next;
    }
    pub fn bytes(self: *Cursor, n: usize) Error![]const u8 {
        if (n > self.end - self.pos) return error.InvalidTypeObject;
        const value = self.data[self.pos..][0..n];
        self.pos += n;
        return value;
    }
    pub fn u8Value(self: *Cursor) Error!u8 {
        return (try self.bytes(1))[0];
    }
    pub fn u16Value(self: *Cursor) Error!u16 {
        try self.alignTo(2);
        return std.mem.readInt(u16, (try self.bytes(2))[0..2], .little);
    }
    pub fn u32Value(self: *Cursor) Error!u32 {
        try self.alignTo(4);
        return std.mem.readInt(u32, (try self.bytes(4))[0..4], .little);
    }
    // Preserve global CDR alignment while imposing each nested DHEADER limit.
    pub fn delimited(self: *Cursor) Error!Cursor {
        const n = try self.u32Value();
        if (n > self.end - self.pos) return error.InvalidTypeObject;
        const child = Cursor{ .data = self.data, .pos = self.pos, .end = self.pos + n, .canonical = self.canonical, .references = self.references };
        self.pos += n;
        return child;
    }
};

pub const Writer = struct {
    out: Result = .{},
    pub fn bytes(self: *Writer, value: []const u8) Error!void {
        if (value.len > self.out.bytes.len - self.out.len) return error.BufferTooSmall;
        @memcpy(self.out.bytes[self.out.len..][0..value.len], value);
        self.out.len += value.len;
    }
    pub fn alignTo(self: *Writer, alignment: usize) Error!void {
        const n = std.mem.alignForward(usize, self.out.len, alignment) - self.out.len;
        try self.bytes((&[_]u8{0} ** 4)[0..n]);
    }
    pub fn u8Value(self: *Writer, value: u8) Error!void {
        try self.bytes(&.{value});
    }
    pub fn u16Value(self: *Writer, value: u16) Error!void {
        try self.alignTo(2);
        var data: [2]u8 = undefined;
        std.mem.writeInt(u16, &data, value, .little);
        try self.bytes(&data);
    }
    pub fn u32Value(self: *Writer, value: u32) Error!void {
        try self.alignTo(4);
        var data: [4]u8 = undefined;
        std.mem.writeInt(u32, &data, value, .little);
        try self.bytes(&data);
    }
    pub fn begin(self: *Writer) Error!usize {
        try self.u32Value(0);
        return self.out.len - 4;
    }
    pub fn finish(self: *Writer, at: usize) void {
        std.mem.writeInt(u32, self.out.bytes[at..][0..4], @intCast(self.out.len - at - 4), .little);
    }
};
