//! Bounded XCDR2 Complete -> Minimal TypeObject conversion. Input annotations
//! are discarded at their enclosing DHEADER boundary. Nested complete IDs resolve
//! through checked declared or derived mappings; the caller verifies the result hash.
const std = @import("std");
const xt = @import("../xtypes.zig");

pub const Mapping = struct { complete: xt.TypeIdRef, minimal: xt.TypeIdRef };
pub const Resolver = struct {
    context: *anyopaque,
    lookup: *const fn (*anyopaque, xt.TypeIdRef) ?xt.TypeIdRef,
};
const wire = @import("wire.zig");
const annotations_mod = @import("annotations.zig");
pub const Error = wire.Error;
pub const Result = wire.Result;
pub const Reference = wire.Reference;
pub const References = wire.References;
const Cursor = wire.Cursor;
const Writer = wire.Writer;

fn identifier(c: *Cursor, w: *Writer, resolver: Resolver, depth: usize) Error!void {
    if (depth >= 16) return error.InvalidTypeObject;
    const kind = try c.u8Value();
    if (kind == xt.EK_COMPLETE or kind == xt.EK_MINIMAL or kind == xt.TI_STRONGLY_CONNECTED_COMPONENT) {
        var child: Cursor = undefined;
        const input = if (kind == xt.TI_STRONGLY_CONNECTED_COMPONENT) blk: {
            child = try c.delimited();
            break :blk &child;
        } else c;
        const inner = if (kind == xt.TI_STRONGLY_CONNECTED_COMPONENT) try input.u8Value() else kind;
        if (inner != xt.EK_COMPLETE and inner != xt.EK_MINIMAL) return error.InvalidTypeObject;
        const hash_offset = input.pos;
        var id = xt.TypeIdRef{ .kind = inner, .hash = (try input.bytes(14))[0..14].* };
        if (kind == xt.TI_STRONGLY_CONNECTED_COMPONENT) {
            id.scc_length = @bitCast(try input.u32Value());
            id.scc_index = @bitCast(try input.u32Value());
            if (id.scc_length <= 0 or id.scc_index <= 0 or id.scc_index > id.scc_length) return error.InvalidTypeObject;
            if (c.canonical != null and input.pos != input.end) return error.UnsupportedType;
        }
        if (c.references) |refs| {
            if (refs.count == refs.items.len) return error.InvalidTypeObject;
            refs.items[refs.count] = .{ .id = id, .hash_offset = hash_offset };
            refs.count += 1;
        }
        const minimal = if (inner == xt.EK_MINIMAL) id else resolver.lookup(resolver.context, id) orelse return error.MissingMapping;
        if (minimal.kind != xt.EK_MINIMAL) return error.InvalidTypeObject;
        if (minimal.scc_length != 0) {
            if (minimal.scc_length <= 0 or minimal.scc_index <= 0 or minimal.scc_index > minimal.scc_length) return error.InvalidTypeObject;
            try w.u8Value(xt.TI_STRONGLY_CONNECTED_COMPONENT);
            const header = try w.begin();
            try w.u8Value(xt.EK_MINIMAL);
            try w.bytes(&minimal.hash);
            try w.u32Value(@bitCast(minimal.scc_length));
            try w.u32Value(@bitCast(minimal.scc_index));
            w.finish(header);
        } else {
            try w.u8Value(xt.EK_MINIMAL);
            try w.bytes(&minimal.hash);
        }
        return;
    }
    try w.u8Value(kind);
    switch (kind) {
        xt.TK_NONE, xt.TK_BOOLEAN, xt.TK_BYTE, xt.TK_INT8, xt.TK_UINT8, xt.TK_INT16, xt.TK_INT32, xt.TK_INT64, xt.TK_UINT16, xt.TK_UINT32, xt.TK_UINT64, xt.TK_FLOAT32, xt.TK_FLOAT64, xt.TK_FLOAT128, xt.TK_CHAR8, xt.TK_CHAR16 => {},
        xt.TI_STRING8_SMALL, xt.TI_STRING16_SMALL => try w.u8Value(try c.u8Value()),
        xt.TI_STRING8_LARGE, xt.TI_STRING16_LARGE => try w.u32Value(try c.u32Value()),
        xt.TI_PLAIN_SEQUENCE_SMALL, xt.TI_PLAIN_SEQUENCE_LARGE, xt.TI_PLAIN_ARRAY_SMALL, xt.TI_PLAIN_ARRAY_LARGE, xt.TI_PLAIN_MAP_SMALL, xt.TI_PLAIN_MAP_LARGE => {
            const equiv = try c.u8Value();
            if (equiv != xt.EK_BOTH and equiv != xt.EK_MINIMAL and equiv != xt.EK_COMPLETE) return error.InvalidTypeObject;
            try w.u8Value(if (equiv == xt.EK_COMPLETE) xt.EK_MINIMAL else equiv);
            try w.u16Value(try c.u16Value());
            if (kind == xt.TI_PLAIN_ARRAY_SMALL or kind == xt.TI_PLAIN_ARRAY_LARGE) {
                const count = try c.u32Value();
                if (count > 64) return error.InvalidTypeObject;
                try w.u32Value(count);
                for (0..count) |_| {
                    if (kind == xt.TI_PLAIN_ARRAY_SMALL) try w.u8Value(try c.u8Value()) else try w.u32Value(try c.u32Value());
                }
            } else if (kind == xt.TI_PLAIN_SEQUENCE_SMALL or kind == xt.TI_PLAIN_MAP_SMALL) {
                try w.u8Value(try c.u8Value());
            } else try w.u32Value(try c.u32Value());
            try identifier(c, w, resolver, depth + 1);
            if (kind == xt.TI_PLAIN_MAP_SMALL or kind == xt.TI_PLAIN_MAP_LARGE) {
                try w.u16Value(try c.u16Value());
                try identifier(c, w, resolver, depth + 1);
            }
        },
        else => return error.UnsupportedType,
    }
}

fn memberName(c: *Cursor, w: *Writer) Error!void {
    const n = try c.u32Value();
    if (n == 0 or n > 257) return error.InvalidTypeObject;
    const name = try c.bytes(n);
    if (name[n - 1] != 0 or std.mem.indexOfScalar(u8, name[0 .. n - 1], 0) != null) return error.InvalidTypeObject;
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(name[0 .. n - 1], &digest, .{});
    try w.bytes(digest[0..4]);
}

fn flagsAndId(c: *Cursor, w: *Writer, resolver: Resolver) Error!void {
    try w.u16Value(try c.u16Value());
    try identifier(c, w, resolver, 0);
}

fn count32(c: *Cursor, w: *Writer) Error!u32 {
    const n = try c.u32Value();
    if (n > 1024) return error.InvalidTypeObject;
    try w.u32Value(n);
    return n;
}

/// Supports structs, unions, enums, aliases, bitmasks, bitsets and named
/// sequence/array/map and annotation objects. SCC object hashes require component verification
/// by the caller rather than an individual TypeObject hash.
pub fn convert(object: []const u8, resolver: Resolver) Error!Result {
    return convertImpl(object, resolver, null, null);
}

fn convertImpl(object: []const u8, resolver: Resolver, canonical: ?[]u8, references: ?*References) Error!Result {
    var parent = Cursor{ .data = object, .end = object.len, .canonical = canonical, .references = references };
    var c = try parent.delimited();
    if (parent.pos != parent.end) return error.InvalidTypeObject;
    const equiv = try c.u8Value();
    if (equiv != xt.EK_COMPLETE and equiv != xt.EK_MINIMAL) return error.InvalidTypeObject;
    const complete = equiv == xt.EK_COMPLETE;
    const kind = try c.u8Value();
    var w = Writer{};
    const root = try w.begin();
    try w.u8Value(xt.EK_MINIMAL);
    try w.u8Value(kind);
    // These complete type bodies are appendable. MinimalArrayType is final.
    const has_body_header = kind == xt.TK_BITMASK or kind == xt.TK_BITSET or (complete and kind == 0x61);
    if (has_body_header) c = try c.delimited();
    const body = if (has_body_header and kind != 0x61) try w.begin() else null;
    try w.u16Value(try c.u16Value());
    var header = try c.delimited();
    const minimal_header = try w.begin();
    switch (kind) {
        xt.TK_STRUCTURE => try identifier(&header, &w, resolver, 0),
        xt.TK_ENUM, xt.TK_BITMASK => try w.u16Value(try header.u16Value()),
        0x60, 0x62 => try w.u32Value(try header.u32Value()), // sequence/map bound
        0x61 => { // array bound_seq
            const n = try count32(&header, &w);
            for (0..n) |_| try w.u32Value(try header.u32Value());
        },
        xt.TK_ALIAS, xt.TK_UNION, xt.TK_BITSET, xt.TK_ANNOTATION => {},
        else => return error.UnsupportedType,
    }
    w.finish(minimal_header);
    if (complete) {
        if (kind == xt.TK_ANNOTATION) {
            const name = try annotations_mod.string(&header, 256);
            if (references) |refs| refs.type_name = name;
        } else if (kind == 0x60 or kind == 0x62) {
            const present = try header.u8Value();
            if (present > 1) return error.InvalidTypeObject;
            if (present == 1) {
                const name = try typeDetail(&header);
                if (references) |refs| refs.type_name = name;
            }
        } else {
            const name = try typeDetail(&header);
            if (references) |refs| refs.type_name = name;
        }
    }
    if (canonical != null and header.pos != header.end) return error.UnsupportedType;
    if (kind == xt.TK_ANNOTATION) try annotationParameters(&c, &w, resolver, complete);
    if (kind == xt.TK_ALIAS or kind == xt.TK_UNION or kind == 0x60 or kind == 0x61 or kind == 0x62) {
        var common = try c.delimited();
        const out_common = try w.begin();
        try flagsAndId(&common, &w, resolver);
        if (complete) {
            if (kind == xt.TK_UNION) try annotations_mod.typeAnnotations(&common, skipIdentifier) else try annotations(&common);
        }
        if (canonical != null and common.pos != common.end) return error.UnsupportedType;
        w.finish(out_common);
        if (kind == 0x62) {
            common = try c.delimited();
            const out_value = try w.begin();
            try flagsAndId(&common, &w, resolver);
            if (complete) try annotations(&common);
            if (canonical != null and common.pos != common.end) return error.UnsupportedType;
            w.finish(out_value);
        }
    }
    if (kind == xt.TK_STRUCTURE or kind == xt.TK_UNION or kind == xt.TK_ENUM or kind == xt.TK_BITMASK or kind == xt.TK_BITSET) {
        var seq = try c.delimited();
        const out_seq = try w.begin();
        const n = try count32(&seq, &w);
        for (0..n) |_| {
            var member = try seq.delimited();
            const out_member = try w.begin();
            switch (kind) {
                xt.TK_STRUCTURE, xt.TK_UNION => {
                    try w.u32Value(try member.u32Value());
                    try flagsAndId(&member, &w, resolver);
                    if (kind == xt.TK_UNION) {
                        const labels = try count32(&member, &w);
                        for (0..labels) |_| try w.u32Value(try member.u32Value());
                    }
                },
                xt.TK_ENUM => {
                    var common = try member.delimited();
                    const out_common = try w.begin();
                    try w.u32Value(try common.u32Value());
                    try w.u16Value(try common.u16Value());
                    w.finish(out_common);
                },
                xt.TK_BITMASK, xt.TK_BITSET => {
                    try w.u16Value(try member.u16Value());
                    try w.u16Value(try member.u16Value());
                    if (kind == xt.TK_BITSET) {
                        try w.u8Value(try member.u8Value());
                        try w.u8Value(try member.u8Value());
                    }
                },
                else => unreachable,
            }
            if (complete) try memberName(&member, &w) else try w.bytes(try member.bytes(4));
            if (complete) try annotations(&member);
            if (canonical != null and member.pos != member.end) return error.UnsupportedType;
            w.finish(out_member);
        }
        if (canonical != null and seq.pos != seq.end) return error.UnsupportedType;
        w.finish(out_seq);
    }
    if (canonical != null and c.pos != c.end) return error.UnsupportedType;
    if (body) |at| w.finish(at);
    w.finish(root);
    return w.out;
}

fn skipIdentifier(c: *Cursor) Error!void {
    var ignored = Writer{};
    var context: u8 = 0;
    try identifier(c, &ignored, .{ .context = &context, .lookup = identityMinimal }, 0);
}

fn annotations(c: *Cursor) Error!void {
    try annotations_mod.member(c, skipIdentifier);
}

fn typeDetail(c: *Cursor) Error![]const u8 {
    return annotations_mod.typeDetail(c, skipIdentifier);
}

fn annotationParameters(c: *Cursor, w: *Writer, resolver: Resolver, complete: bool) Error!void {
    var sequence = try c.delimited();
    const count = try sequence.u32Value();
    if (count > annotations_mod.max_parameters) return error.InvalidTypeObject;
    const Range = struct { hash: [4]u8, start: usize, end: usize };
    var ranges: [annotations_mod.max_parameters]Range = undefined;
    var storage = Writer{};
    var previous_name: []const u8 = "";
    var previous_hash: ?[4]u8 = null;
    for (0..count) |i| {
        var parameter = try sequence.delimited();
        const start = try storage.begin();
        try flagsAndId(&parameter, &storage, resolver);
        var hash: [4]u8 = undefined;
        if (complete) {
            const name = try annotations_mod.string(&parameter, 256);
            if (name.len == 0 or (i != 0 and std.mem.order(u8, previous_name, name) != .lt)) return error.InvalidTypeObject;
            previous_name = name;
            var digest: [16]u8 = undefined;
            std.crypto.hash.Md5.hash(name, &digest, .{});
            hash = digest[0..4].*;
        } else {
            hash = (try parameter.bytes(4))[0..4].*;
            if (previous_hash) |previous| if (std.mem.order(u8, &previous, &hash) != .lt) return error.InvalidTypeObject;
            previous_hash = hash;
        }
        try storage.bytes(&hash);
        try annotations_mod.value(&parameter, &storage);
        if (parameter.pos != parameter.end) return error.UnsupportedType;
        storage.finish(start);
        ranges[i] = .{ .hash = hash, .start = start, .end = storage.out.len };
    }
    if (sequence.pos != sequence.end) return error.UnsupportedType;
    const active = ranges[0..count];
    std.mem.sort(Range, active, {}, struct {
        fn less(_: void, a: Range, b: Range) bool {
            return std.mem.order(u8, &a.hash, &b.hash) == .lt;
        }
    }.less);
    const header = try w.begin();
    try w.u32Value(count);
    for (active, 0..) |range, i| {
        if (i > 0 and std.mem.eql(u8, &range.hash, &active[i - 1].hash)) return error.InvalidTypeObject;
        try w.alignTo(4);
        try w.bytes(storage.out.bytes[range.start..range.end]);
    }
    w.finish(header);
}

fn identityMinimal(_: *anyopaque, complete: xt.TypeIdRef) ?xt.TypeIdRef {
    var minimal = complete;
    minimal.kind = xt.EK_MINIMAL;
    return minimal;
}

/// Hash the canonical TypeObject serialization rather than transport padding.
/// FastDDS may reuse a buffer whose CDR alignment bytes are nonzero. Normalize
/// only padding proven by the schema; unknown extensions return null.
pub fn normalizedTypeObjectHash(object: []const u8) ?[14]u8 {
    if (object.len > 65536) return null;
    var copy: [65536]u8 = undefined;
    @memcpy(copy[0..object.len], object);
    var context: u8 = 0;
    _ = convertImpl(object, .{ .context = &context, .lookup = identityMinimal }, copy[0..object.len], null) catch return null;
    return xt.typeHash(copy[0..object.len]);
}

/// Normalize schema-proven CDR padding and identify hash fields without
/// searching byte patterns. Both Complete and Minimal objects are supported.
pub fn canonicalize(object: []const u8, output: []u8, references: *References) Error!void {
    if (output.len != object.len) return error.BufferTooSmall;
    @memcpy(output, object);
    references.* = .{};
    var context: u8 = 0;
    _ = try convertImpl(object, .{ .context = &context, .lookup = identityMinimal }, output, references);
}

/// Compatibility name retained for existing TypeLookup callers.
pub const normalizedCompleteHash = normalizedTypeObjectHash;
