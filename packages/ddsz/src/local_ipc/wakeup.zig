//! Wake mapping ownership and bounded native wake targets.
const std = @import("std");
const ipc = @import("ipc");
const types = @import("../rtps/types.zig");

/// Ownership of name transfers only when creation succeeds. A colliding
/// registry entry remains owned by its creator and is never adopted here.
pub fn tryCreate(bus: anytype, name: []u8) bool {
    if ((bus.registry.metadata(name) catch return false) != null) return false;
    const opened = bus.registry.createOrOpen(name, .{
        .name = name,
        .max_mapping_bytes = bus.budget.available(),
        .block_size = 4096,
        .block_count = 2,
        .ring_capacity = 2,
        .max_subscribers = 1,
    }) catch return false;
    if (!opened.created) {
        opened.topic.deinit();
        return false;
    }
    bus.budget.charge(opened.topic.segment.mappedSize()) catch {
        opened.topic.deinit();
        _ = bus.registry.remove(name);
        return false;
    };
    bus.wake_topic = opened.topic;
    bus.wake_name = name;
    return true;
}

pub fn create(bus: anytype) void {
    for (0..4) |_| {
        const name = std.fmt.allocPrint(bus.allocator, "ddsz_wake_{d}_{d}_{x}", .{
            bus.domain_id, std.os.linux.getpid(), ipc.platform.randomU32(),
        }) catch return;
        if (tryCreate(bus, name)) return;
        bus.allocator.free(name);
    }
}

pub fn destroyOwned(bus: anytype) void {
    if (bus.wake_topic) |topic| {
        bus.budget.release(topic.segment.mappedSize());
        topic.deinit();
        bus.wake_topic = null;
    }
    if (bus.wake_name) |name| {
        _ = bus.registry.remove(name);
        bus.allocator.free(name);
        bus.wake_name = null;
    }
}

pub fn releaseTargetsLocked(bus: anytype, entry: anytype) void {
    const count = entry.wake_count.swap(0, .acq_rel);
    for (entry.wake_targets[0..count]) |target| {
        bus.budget.release(target.topic.segment.mappedSize());
        target.topic.deinit();
        bus.allocator.free(target.name);
    }
}

fn missing(path: [*:0]const u8) bool {
    return switch (std.c.errno(std.c.access(path, 0))) {
        .NOENT, .NOTDIR => true,
        else => false,
    };
}

fn removeRegistration(bus: anytype, entry: anytype, generation: u32, name: []const u8) void {
    var topic_buf: [128]u8 = undefined;
    const topic_name = if (generation == entry.generation) entry.ipc_name else if (generation == 0) entry.base_ipc_name else std.fmt.bufPrint(&topic_buf, "{s}_g{d}", .{ entry.base_ipc_name, generation }) catch return;
    var path_buf: [768]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "{s}/readers/{s}/{s}", .{ bus.registry_dir, topic_name, name }) catch return;
    _ = std.c.unlink(path.ptr);
}

/// Publishers also hold the bus mutex while using these mappings, so
/// removing an inactive target can immediately release its VMA and fd.
pub fn refreshLocked(bus: anytype, entry: anytype) void {
    var dir_buf: [512]u8 = undefined;
    const dir_path = std.fmt.bufPrintZ(&dir_buf, "{s}/readers/{s}", .{ bus.registry_dir, entry.ipc_name }) catch return;
    const now = types.monotonicNanos();
    var count: usize = entry.wake_count.load(.acquire);
    var index: usize = 0;
    while (index < count) {
        var target = entry.wake_targets[index];
        var path_buf: [768]u8 = undefined;
        const path = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ dir_path, target.name }) catch {
            index += 1;
            continue;
        };
        const stale = target.topic.segment.isStale();
        var metadata_failed = false;
        const descriptor = bus.registry.metadata(target.name) catch blk: {
            if (!stale) {
                index += 1;
                continue;
            }
            metadata_failed = true;
            break :blk null;
        };
        const same_mapping = if (descriptor) |record|
            record.segment_id == target.topic.segmentId() and
                record.generation == target.topic.header.generation and
                record.total_size == target.topic.header.total_size and
                record.owner_pid == target.topic.header.owner_pid
        else
            false;
        var keep = same_mapping and !stale;
        if (keep and !missing(path.ptr)) {
            target.registration_generation = entry.generation;
            target.last_seen_ns = now;
        } else if (keep and target.registration_generation != entry.generation) {
            // A reader follows a generation notice asynchronously. Keep its
            // wake mapping while it is registered on the previous generation,
            // including the short unlink/create gap during migration.
            var old_name_buf: [128]u8 = undefined;
            const old_name = if (target.registration_generation == 0) entry.base_ipc_name else std.fmt.bufPrint(&old_name_buf, "{s}_g{d}", .{ entry.base_ipc_name, target.registration_generation }) catch return;
            var old_path_buf: [768]u8 = undefined;
            const old_path = std.fmt.bufPrintZ(&old_path_buf, "{s}/readers/{s}/{s}", .{ bus.registry_dir, old_name, target.name }) catch return;
            if (!missing(old_path.ptr)) {
                target.last_seen_ns = now;
            } else {
                keep = now < target.last_seen_ns or now - target.last_seen_ns < 300 * std.time.ns_per_ms;
            }
        } else {
            keep = false;
        }
        if (keep) {
            entry.wake_targets[index] = target;
            index += 1;
            continue;
        }
        if (!metadata_failed and (descriptor == null or (stale and same_mapping))) {
            if (stale and same_mapping) _ = bus.registry.remove(target.name);
            removeRegistration(bus, entry, entry.generation, target.name);
            if (target.registration_generation != entry.generation)
                removeRegistration(bus, entry, target.registration_generation, target.name);
        }
        count -= 1;
        entry.wake_targets[index] = entry.wake_targets[count];
        entry.wake_count.store(@intCast(count), .release);
        bus.budget.release(target.topic.segment.mappedSize());
        target.topic.deinit();
        bus.allocator.free(target.name);
    }
    const dir = std.c.opendir(dir_path.ptr) orelse return;
    defer _ = std.c.closedir(dir);
    while (std.c.readdir(dir)) |item| {
        if (count == entry.wake_targets.len) break;
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&item.name)));
        if (!std.mem.startsWith(u8, name, "ddsz_wake_")) continue;
        var known = false;
        for (entry.wake_targets[0..count]) |target| if (std.mem.eql(u8, target.name, name)) {
            known = true;
            break;
        };
        if (known) continue;
        const maybe = bus.registry.openBounded(name, bus.budget.available()) catch continue;
        const topic = maybe orelse {
            // A dead owner's metadata was purged by the registry; remove its
            // registration too so future scans do not revisit it forever.
            var path_buf: [768]u8 = undefined;
            const path = std.fmt.bufPrintZ(&path_buf, "{s}/{s}", .{ dir_path, name }) catch continue;
            _ = std.c.unlink(path.ptr);
            continue;
        };
        const name_copy = bus.allocator.dupe(u8, name) catch {
            topic.deinit();
            continue;
        };
        bus.budget.charge(topic.segment.mappedSize()) catch {
            topic.deinit();
            bus.allocator.free(name_copy);
            continue;
        };
        entry.wake_targets[count] = .{ .topic = topic, .name = name_copy, .registration_generation = entry.generation, .last_seen_ns = now };
        count += 1;
        entry.wake_count.store(@intCast(count), .release);
    }
}

fn countFds() !usize {
    const dir = std.c.opendir("/proc/self/fd") orelse return error.OpenFailed;
    defer _ = std.c.closedir(dir);
    var count: usize = 0;
    while (std.c.readdir(dir)) |item| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&item.name)));
        if (name.len != 0 and name[0] != '.') count += 1;
    }
    return count;
}

test "local IPC wake ownership rejects a borrowed name and closes owned registration" {
    const Bus = @import("../local_bus.zig").Bus;
    const allocator = std.testing.allocator;
    const dir = try std.fmt.allocPrint(allocator, "/tmp/ddsz-wake-owner-{d}", .{std.os.linux.getpid()});
    defer allocator.free(dir);
    defer std.Io.Dir.cwd().deleteTree(std.testing.io, dir) catch {};
    const baseline_fds = try countFds();
    const a = try Bus.create(allocator, 181, dir, 128, 1024 * 1024, 1024 * 1024, 0, false, false);
    var a_alive = true;
    defer if (a_alive) a.deinit();
    const b = try Bus.create(allocator, 181, dir, 128, 1024 * 1024, 1024 * 1024, 0, false, false);
    var b_alive = true;
    defer if (b_alive) b.deinit();
    const a_name = try allocator.dupe(u8, a.wake_name orelse return error.MissingWake);
    defer allocator.free(a_name);
    const b_name = try allocator.dupe(u8, b.wake_name orelse return error.MissingWake);
    defer allocator.free(b_name);
    const candidate = try allocator.dupe(u8, b_name);
    defer allocator.free(candidate);
    const mapped = a.memoryStats().mapped_bytes;
    const opened_fds = try countFds();
    try std.testing.expect(!tryCreate(a, candidate));
    try std.testing.expectEqualStrings(a_name, a.wake_name.?);
    try std.testing.expectEqual(mapped, a.memoryStats().mapped_bytes);
    try std.testing.expectEqual(opened_fds, try countFds());
    var registry = a.registry;
    registry.root = dir;
    a.deinit();
    a_alive = false;
    try std.testing.expect((try registry.open(a_name)) == null);
    const peer = (try registry.open(b_name)) orelse return error.MissingPeerWake;
    peer.deinit();
    b.deinit();
    b_alive = false;
    try std.testing.expect((try registry.open(b_name)) == null);
    try std.testing.expectEqual(baseline_fds, try countFds());
}
