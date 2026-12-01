//! Applied annotation layouts and literal default values from DDS-XTypes 1.3.
const std = @import("std");
const xt = @import("../xtypes.zig");
const wire = @import("wire.zig");
const Cursor = wire.Cursor;
const Writer = wire.Writer;
const Error = wire.Error;
pub const IdentifierReader = *const fn (*Cursor) Error!void;
pub const max_parameters = 128;

fn present(c: *Cursor) Error!bool {
    const flag = try c.u8Value();
    if (flag > 1) return error.InvalidTypeObject;
    return flag == 1;
}
pub fn string(c: *Cursor, maximum: usize) Error![]const u8 {
    const n = try c.u32Value();
    if (n == 0 or n - 1 > maximum) return error.InvalidTypeObject;
    const bytes = try c.bytes(n);
    if (bytes[n - 1] != 0) return error.InvalidTypeObject;
    return bytes[0 .. n - 1];
}
fn stringValue(c: *Cursor, w: ?*Writer) Error!void {
    const bytes = try string(c, 128);
    if (w) |out| {
        try out.u32Value(@intCast(bytes.len + 1));
        try out.bytes(bytes);
        try out.u8Value(0);
    }
}
fn scalar(c: *Cursor, w: ?*Writer, size: usize, alignment: usize) Error!void {
    try c.alignTo(alignment);
    const data = try c.bytes(size);
    if (w) |out| {
        try out.alignTo(alignment);
        try out.bytes(data);
    }
}

/// Preserves literal bits while validating booleans, string bounds and the
/// discriminated-union layout. XCDR2 caps scalar alignment at four bytes.
pub fn value(c: *Cursor, w: ?*Writer) Error!void {
    const kind = try c.u8Value();
    if (w) |out| try out.u8Value(kind);
    switch (kind) {
        xt.TK_BOOLEAN => {
            const boolean = try c.u8Value();
            if (boolean > 1) return error.InvalidTypeObject;
            if (w) |out| try out.u8Value(boolean);
        },
        xt.TK_BYTE, xt.TK_INT8, xt.TK_UINT8, xt.TK_CHAR8 => try scalar(c, w, 1, 1),
        xt.TK_INT16, xt.TK_UINT16, xt.TK_CHAR16 => try scalar(c, w, 2, 2),
        xt.TK_INT32, xt.TK_UINT32, xt.TK_FLOAT32, xt.TK_ENUM => try scalar(c, w, 4, 4),
        xt.TK_INT64, xt.TK_UINT64, xt.TK_FLOAT64 => try scalar(c, w, 8, 4),
        xt.TK_FLOAT128 => try scalar(c, w, 16, 4),
        xt.TK_STRING8 => try stringValue(c, w),
        xt.TK_STRING16 => {
            const count = try c.u32Value();
            if (count > 128) return error.InvalidTypeObject;
            if (w) |out| try out.u32Value(count);
            try scalar(c, w, @as(usize, count) * 2, 2);
        },
        else => {
            // Unknown literal kinds use ExtendedAnnotationParameterValue,
            // whose currently defined mutable body is empty.
            const extended = try c.delimited();
            if (extended.pos != extended.end) return error.UnsupportedType;
            if (w) |out| try out.u32Value(0);
        },
    }
}
fn finish(c: *const Cursor) Error!void {
    if (c.pos != c.end) return error.UnsupportedType;
}
fn custom(c: *Cursor, readIdentifier: IdentifierReader) Error!void {
    if (!try present(c)) return;
    var sequence = try c.delimited();
    const count = try sequence.u32Value();
    if (count > 128) return error.InvalidTypeObject;
    for (0..count) |_| {
        var annotation = try sequence.delimited();
        if (annotation.pos >= annotation.end) return error.InvalidTypeObject;
        const kind = annotation.data[annotation.pos];
        if (kind != xt.EK_COMPLETE and kind != xt.EK_MINIMAL and kind != xt.TI_STRONGLY_CONNECTED_COMPONENT) return error.InvalidTypeObject;
        try readIdentifier(&annotation);
        if (try present(&annotation)) {
            var parameters = try annotation.delimited();
            const n = try parameters.u32Value();
            if (n > max_parameters) return error.InvalidTypeObject;
            var previous: ?[4]u8 = null;
            for (0..n) |_| {
                var parameter = try parameters.delimited();
                const name = (try parameter.bytes(4))[0..4].*;
                if (previous) |old| if (std.mem.order(u8, &old, &name) != .lt) return error.InvalidTypeObject;
                previous = name;
                try value(&parameter, null);
                try finish(&parameter);
            }
            try finish(&parameters);
        }
        try finish(&annotation);
    }
    try finish(&sequence);
}

pub fn member(c: *Cursor, readIdentifier: IdentifierReader) Error!void {
    if (try present(c)) {
        var builtin = try c.delimited();
        if (try present(&builtin)) _ = try string(&builtin, 65535);
        if (try present(&builtin)) try value(&builtin, null);
        if (try present(&builtin)) try value(&builtin, null);
        if (try present(&builtin)) _ = try string(&builtin, 65535);
        try finish(&builtin);
    }
    try custom(c, readIdentifier);
}

pub fn typeAnnotations(c: *Cursor, readIdentifier: IdentifierReader) Error!void {
    if (try present(c)) {
        var builtin = try c.delimited();
        if (try present(&builtin)) {
            _ = try string(&builtin, 32); // placement
            _ = try string(&builtin, 32); // language
            _ = try string(&builtin, 65535); // verbatim text
        }
        try finish(&builtin);
    }
    try custom(c, readIdentifier);
}

pub fn typeDetail(c: *Cursor, readIdentifier: IdentifierReader) Error![]const u8 {
    try typeAnnotations(c, readIdentifier);
    return string(c, 256);
}
