//! Verification and projection of complete recursive TypeObject components.
//! A component is accepted only after all members, its canonical sequence hash
//! and its internal strongly-connected graph have been verified.
const std = @import("std");
const xt = @import("../xtypes.zig");
const conversion = @import("complete_to_minimal.zig");
pub const max_members = 64;
pub const Error = conversion.Error || error{ OutOfMemory, InvalidComponent, InvalidMapping };

pub fn validId(id: xt.TypeIdRef) bool {
    return (id.kind == xt.EK_MINIMAL or id.kind == xt.EK_COMPLETE) and
        id.scc_length > 0 and id.scc_length <= max_members and id.scc_index > 0 and id.scc_index <= id.scc_length;
}
fn sameComponent(a: xt.TypeIdRef, b: xt.TypeIdRef) bool {
    return a.kind == b.kind and a.scc_length == b.scc_length and std.mem.eql(u8, &a.hash, &b.hash);
}

pub fn verify(gpa: std.mem.Allocator, id: xt.TypeIdRef, objects: []const []const u8) Error!void {
    if (!validId(id) or objects.len != @as(usize, @intCast(id.scc_length))) return error.InvalidComponent;
    var normalized: [max_members][]u8 = .{&.{}} ** max_members;
    defer for (normalized[0..objects.len]) |object| if (object.len != 0) gpa.free(object);
    var edges: [max_members]u64 = .{0} ** max_members;
    var previous_name: []const u8 = "";
    for (objects, 0..) |object, index| {
        if (object.len < 6 or object[4] != id.kind) return error.InvalidComponent;
        normalized[index] = try gpa.alloc(u8, object.len);
        var refs = conversion.References{};
        try conversion.canonicalize(object, normalized[index], &refs);
        if (id.kind == xt.EK_COMPLETE and refs.type_name.len != 0) {
            if (previous_name.len != 0 and std.mem.order(u8, previous_name, refs.type_name) != .lt) return error.InvalidComponent;
            previous_name = refs.type_name;
        }
        for (refs.items[0..refs.count]) |reference| {
            const target = reference.id;
            if (target.kind != id.kind or !std.mem.eql(u8, &target.hash, &id.hash)) continue;
            if (!sameComponent(id, target) or !validId(target)) return error.InvalidComponent;
            edges[index] |= @as(u64, 1) << @intCast(target.scc_index - 1);
            @memset(normalized[index][reference.hash_offset..][0..14], 0);
        }
    }
    const hash = xt.sccHashObjects(normalized[0..objects.len]);
    if (!std.mem.eql(u8, &hash, &id.hash)) return error.InvalidComponent;
    for (0..objects.len) |via| for (0..objects.len) |from| {
        if ((edges[from] & (@as(u64, 1) << @intCast(via))) != 0) edges[from] |= edges[via];
    };
    const all: u64 = if (objects.len == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(objects.len)) - 1;
    for (edges[0..objects.len]) |reachable| if (reachable != all) return error.InvalidComponent;
}

pub const Converted = struct {
    objects: [][]u8,
    ids: []xt.TypeIdRef,
    mappings: []conversion.Mapping,
    pub fn deinit(self: *Converted, gpa: std.mem.Allocator) void {
        for (self.objects) |object| if (object.len != 0) gpa.free(object);
        gpa.free(self.objects);
        gpa.free(self.ids);
        gpa.free(self.mappings);
    }
};
const Context = struct {
    source: xt.TypeIdRef,
    indices: [max_members]i32 = undefined,
    hash: [14]u8 = .{0} ** 14,
    outer: conversion.Resolver,
    fn lookup(raw: *anyopaque, id: xt.TypeIdRef) ?xt.TypeIdRef {
        const self: *Context = @ptrCast(@alignCast(raw));
        if (sameComponent(self.source, id) and validId(id)) {
            return .{ .kind = xt.EK_MINIMAL, .hash = self.hash, .scc_length = id.scc_length, .scc_index = self.indices[@intCast(id.scc_index - 1)] };
        }
        return self.outer.lookup(self.outer.context, id);
    }
};

/// Optional advertised mappings may reorder the Minimal component. Missing
/// mappings are derived from the validated Complete objects. Any advertised
/// Minimal hash must agree with the computed component projection.
pub fn convert(gpa: std.mem.Allocator, source: xt.TypeIdRef, objects: []const []const u8, advertised: []const ?xt.TypeIdRef, outer: conversion.Resolver) Error!Converted {
    if (source.kind != xt.EK_COMPLETE or advertised.len != objects.len) return error.InvalidComponent;
    try verify(gpa, source, objects);
    var context = Context{ .source = source, .outer = outer };
    var used: [max_members]bool = .{false} ** max_members;
    var expected: ?[14]u8 = null;
    for (advertised, 0..) |mapping, index| {
        context.indices[index] = 0;
        if (mapping) |id| {
            if (!validId(id) or id.kind != xt.EK_MINIMAL or @as(usize, @intCast(id.scc_length)) != objects.len) return error.InvalidMapping;
            const target: usize = @intCast(id.scc_index - 1);
            if (used[target]) return error.InvalidMapping;
            used[target] = true;
            context.indices[index] = id.scc_index;
            if (expected) |hash| {
                if (!std.mem.eql(u8, &hash, &id.hash)) return error.InvalidMapping;
            }
            expected = id.hash;
        }
    }
    for (0..objects.len) |index| {
        if (context.indices[index] != 0) continue;
        var target: usize = if (!used[index]) index else 0;
        while (used[target]) : (target += 1) {}
        used[target] = true;
        context.indices[index] = @intCast(target + 1);
    }
    const out_objects = try gpa.alloc([]u8, objects.len);
    for (out_objects) |*object| object.* = &.{};
    errdefer {
        for (out_objects) |object| if (object.len != 0) gpa.free(object);
        gpa.free(out_objects);
    }
    const out_ids = try gpa.alloc(xt.TypeIdRef, objects.len);
    errdefer gpa.free(out_ids);
    const mappings = try gpa.alloc(conversion.Mapping, objects.len);
    errdefer gpa.free(mappings);
    const resolver = conversion.Resolver{ .context = &context, .lookup = Context.lookup };
    for (objects, 0..) |object, index| {
        const result = try conversion.convert(object, resolver);
        out_objects[@intCast(context.indices[index] - 1)] = try gpa.dupe(u8, result.slice());
    }
    context.hash = xt.sccHashObjects(out_objects);
    if (expected) |hash| {
        if (!std.mem.eql(u8, &hash, &context.hash)) return error.InvalidMapping;
    }
    for (objects, 0..) |object, index| {
        const result = try conversion.convert(object, resolver);
        const target: usize = @intCast(context.indices[index] - 1);
        if (out_objects[target].len != result.len) return error.InvalidMapping;
        @memcpy(out_objects[target], result.slice());
        const minimal = xt.TypeIdRef{ .hash = context.hash, .scc_length = source.scc_length, .scc_index = context.indices[index] };
        out_ids[target] = minimal;
        var from = source;
        from.scc_index = @intCast(index + 1);
        mappings[index] = .{ .complete = from, .minimal = minimal };
    }
    try verify(gpa, out_ids[0], out_objects);
    return .{ .objects = out_objects, .ids = out_ids, .mappings = mappings };
}
