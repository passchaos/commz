//! Client-side TypeLookup conversion state. Complete objects wait here until
//! their dependency mappings arrive. Only verified Minimal objects reach the
//! participant's assignability registry.
const std = @import("std");
const xt = @import("../xtypes.zig");
const conversion = @import("complete_to_minimal.zig");
const scc = @import("scc.zig");

pub const Registry = struct {
    context: *anyopaque,
    contains: *const fn (*anyopaque, xt.TypeIdRef) bool,
    store: *const fn (*anyopaque, xt.TypeIdRef, []const u8) bool,
    store_component: ?*const fn (*anyopaque, []const xt.TypeIdRef, []const []const u8) usize = null,
};
pub const Update = struct {
    resolved: usize = 0,
    missing: [32]xt.TypeIdRef = undefined,
    missing_count: usize = 0,
    fn need(self: *Update, id: xt.TypeIdRef) void {
        for (self.missing[0..self.missing_count]) |other| {
            if (std.meta.eql(other, id)) return;
        }
        if (self.missing_count == self.missing.len) return;
        self.missing[self.missing_count] = id;
        self.missing_count += 1;
    }
};

pub const Client = struct {
    const limit = 1024;
    mappings: std.AutoHashMapUnmanaged(xt.TypeIdRef, xt.TypeIdRef) = .empty,
    verified: std.AutoHashMapUnmanaged(xt.TypeIdRef, void) = .empty,
    pending: std.AutoHashMapUnmanaged(xt.TypeIdRef, []u8) = .empty,

    pub fn deinit(self: *Client, gpa: std.mem.Allocator) void {
        var it = self.pending.valueIterator();
        while (it.next()) |object| gpa.free(object.*);
        self.pending.deinit(gpa);
        self.mappings.deinit(gpa);
        self.verified.deinit(gpa);
    }

    const Context = struct {
        client: *Client,
        registry: Registry,
        update: *Update,
        fn lookup(raw: *anyopaque, id: xt.TypeIdRef) ?xt.TypeIdRef {
            const self: *Context = @ptrCast(@alignCast(raw));
            const minimal = self.client.mappings.get(id) orelse {
                self.update.need(id);
                return null;
            };
            if (!self.client.verified.contains(id)) {
                self.update.need(id);
                return null;
            }
            return minimal;
        }
    };

    fn rejectComponent(self: *Client, gpa: std.mem.Allocator, ids: []const xt.TypeIdRef, update: *Update) void {
        // Empty values keep the active iterator valid. Cleanup removes these
        // keys after iteration, so a subsequent valid reply can replace them.
        for (ids) |id| {
            if (self.pending.getPtr(id)) |object| {
                if (object.len != 0) gpa.free(object.*);
                object.* = &.{};
            }
            update.need(id);
        }
    }

    fn resolveComponent(self: *Client, gpa: std.mem.Allocator, id: xt.TypeIdRef, context: *Context) bool {
        // Only the lowest currently present member processes a component.
        var member = id;
        member.scc_index = 1;
        while (member.scc_index < id.scc_index) : (member.scc_index += 1) if (self.pending.contains(member)) return false;
        var objects: [scc.max_members][]const u8 = undefined;
        var ids: [scc.max_members]xt.TypeIdRef = undefined;
        var targets: [scc.max_members]?xt.TypeIdRef = undefined;
        const count: usize = @intCast(id.scc_length);
        var complete = true;
        for (0..count) |index| {
            member.scc_index = @intCast(index + 1);
            ids[index] = member;
            targets[index] = self.mappings.get(member);
            objects[index] = self.pending.get(member) orelse blk: {
                context.update.need(member);
                complete = false;
                break :blk &.{};
            };
        }
        if (!complete) return false;
        const store = context.registry.store_component orelse return false;
        if (id.kind == xt.EK_MINIMAL) {
            scc.verify(gpa, id, objects[0..count]) catch |err| {
                if (err == error.InvalidComponent or err == error.InvalidTypeObject) self.rejectComponent(gpa, ids[0..count], context.update);
                return false;
            };
            context.update.resolved += store(context.registry.context, ids[0..count], objects[0..count]);
            for (ids[0..count]) |key| if (!context.registry.contains(context.registry.context, key)) return false;
            self.verified.ensureUnusedCapacity(gpa, @intCast(count)) catch return false;
            for (ids[0..count]) |key| self.verified.putAssumeCapacity(key, {});
        } else {
            var converted = scc.convert(gpa, id, objects[0..count], targets[0..count], .{ .context = context, .lookup = Context.lookup }) catch |err| {
                if (err == error.InvalidComponent or err == error.InvalidTypeObject) self.rejectComponent(gpa, ids[0..count], context.update);
                return false;
            };
            defer converted.deinit(gpa);
            context.update.resolved += store(context.registry.context, converted.ids, converted.objects);
            for (converted.ids) |key| if (!context.registry.contains(context.registry.context, key)) return false;
            self.verified.ensureUnusedCapacity(gpa, @intCast(count)) catch return false;
            var new_mappings: usize = 0;
            for (converted.mappings) |mapping| if (!self.mappings.contains(mapping.complete)) {
                new_mappings += 1;
            };
            if (self.mappings.count() + new_mappings > limit) return false;
            self.mappings.ensureUnusedCapacity(gpa, @intCast(new_mappings)) catch return false;
            for (converted.mappings) |mapping| {
                self.mappings.putAssumeCapacity(mapping.complete, mapping.minimal);
                self.verified.putAssumeCapacity(mapping.complete, {});
            }
        }
        return true;
    }

    pub fn ingest(self: *Client, gpa: std.mem.Allocator, reply: *const xt.ParsedReply, registry: Registry) Update {
        var update = Update{};
        for (reply.mappings[0..reply.mapping_count]) |mapping| {
            if (mapping.complete.kind != xt.EK_COMPLETE or mapping.minimal.kind != xt.EK_MINIMAL or
                (mapping.complete.scc_length != 0 and (!scc.validId(mapping.complete) or !scc.validId(mapping.minimal)))) continue;
            // Only a verified mapping is immutable. A bad early reply must
            // not poison a later correct mapping for the same complete ID.
            if (self.verified.contains(mapping.complete)) continue;
            if (!self.mappings.contains(mapping.complete) and self.mappings.count() >= limit) continue;
            self.mappings.put(gpa, mapping.complete, mapping.minimal) catch continue;
        }
        for (reply.pairs[0..reply.count]) |pair| {
            const id = xt.TypeIdRef{ .kind = pair.kind, .hash = pair.hash, .scc_length = pair.scc_length, .scc_index = pair.scc_index };
            if (pair.object.len < 6 or pair.object[4] != pair.kind) continue;
            if (id.scc_length != 0) {
                if (!scc.validId(id) or self.verified.contains(id) or self.pending.contains(id) or self.pending.count() >= limit or pair.object.len > 65536) continue;
                const owned = gpa.dupe(u8, pair.object) catch continue;
                self.pending.put(gpa, id, owned) catch {
                    gpa.free(owned);
                    continue;
                };
                continue;
            }
            if (id.scc_length == 0 and !std.mem.eql(u8, &xt.typeHash(pair.object), &id.hash)) {
                const canonical_hash = conversion.normalizedTypeObjectHash(pair.object) orelse continue;
                if (!std.mem.eql(u8, &canonical_hash, &id.hash)) continue;
            }
            if (pair.kind == xt.EK_MINIMAL) {
                if (registry.store(registry.context, id, pair.object)) update.resolved += 1;
            } else if (pair.kind == xt.EK_COMPLETE and id.scc_length == 0 and
                !self.verified.contains(id) and !self.pending.contains(id) and self.pending.count() < limit and pair.object.len <= 65536)
            {
                const object = gpa.dupe(u8, pair.object) catch continue;
                self.pending.put(gpa, id, object) catch {
                    gpa.free(object);
                    continue;
                };
            }
        }
        var context = Context{ .client = self, .registry = registry, .update = &update };
        // A Complete-ID request need not carry a complete_to_minimal pair
        // (FastDDS omits it). Derive a dependency's Minimal ID from its
        // validated Complete object, then retry parents in dependency order.
        var progress = true;
        var passes: usize = 0;
        while (progress and passes < 16) : (passes += 1) {
            progress = false;
            var objects = self.pending.iterator();
            while (objects.next()) |entry| {
                if (self.verified.contains(entry.key_ptr.*) or entry.value_ptr.len == 0) continue;
                if (entry.key_ptr.scc_length != 0) {
                    if (self.resolveComponent(gpa, entry.key_ptr.*, &context)) progress = true;
                    continue;
                }
                const converted = conversion.convert(entry.value_ptr.*, .{ .context = &context, .lookup = Context.lookup }) catch continue;
                const hash = xt.typeHash(converted.slice());
                const minimal = self.mappings.get(entry.key_ptr.*) orelse xt.TypeIdRef{ .hash = hash };
                if (!std.mem.eql(u8, &hash, &minimal.hash)) continue;
                if (!self.mappings.contains(entry.key_ptr.*) and self.mappings.count() >= limit) continue;
                self.mappings.put(gpa, entry.key_ptr.*, minimal) catch continue;
                if (registry.store(registry.context, minimal, converted.slice())) update.resolved += 1;
                if (registry.contains(registry.context, minimal)) {
                    self.verified.put(gpa, entry.key_ptr.*, {}) catch continue;
                    progress = true;
                }
            }
        }
        // Delete completed pending objects after iteration so the hash map's
        // iterator remains valid. Failed/missing conversions stay retryable.
        var done: [limit]xt.TypeIdRef = undefined;
        var done_count: usize = 0;
        var it = self.pending.iterator();
        while (it.next()) |entry| {
            if (self.verified.contains(entry.key_ptr.*) or entry.value_ptr.len == 0) {
                done[done_count] = entry.key_ptr.*;
                done_count += 1;
            }
        }
        for (done[0..done_count]) |id| {
            if (self.pending.fetchRemove(id)) |entry| gpa.free(entry.value);
        }
        return update;
    }
};
