//! Writer history storage and commit under the participant mutex.
const std = @import("std");
const LocalWriter = @import("../writer.zig").LocalWriter;
const sample_mod = @import("../sample.zig");
const Sample = sample_mod.Sample;
const history_arena = @import("../history_arena.zig");
const Error = @import("../participant.zig").Error;

/// Effective history bound: KEEP_ALL is limited by the resource limit
/// rather than the keep-last depth. An enabled DurabilityService policy
/// may retain more history for late joiners than the writer itself.
pub fn depth(writer: *const LocalWriter) usize {
    const ds = writer.qos.durability_service;
    if (ds.enabled) {
        if (ds.history.kind == .keep_all) return @intCast(@max(ds.max_samples, 1));
        const service_depth: usize = @intCast(@max(ds.history.depth, 1));
        if (writer.qos.history.kind == .keep_all) {
            return @max(service_depth, @as(usize, @intCast(@max(writer.qos.resource_limits.max_samples, 1))));
        }
        const writer_depth: usize = @intCast(@max(writer.qos.history.depth, 1));
        return @max(writer_depth, service_depth);
    }
    if (writer.qos.history.kind == .keep_all) {
        return @intCast(@max(writer.qos.resource_limits.max_samples, 1));
    }
    return @intCast(@max(writer.qos.history.depth, 1));
}

/// Copy a payload into history. Payloads are packed into per-writer
/// chunks; a per-sample allocation takes the mmap path for large samples.
pub fn copy(gpa: std.mem.Allocator, writer: *LocalWriter, payload: []const u8) Error!history_arena.Allocation {
    const allocation = writer.history_arena.alloc(gpa, payload.len) catch return error.OutOfMemory;
    @memcpy(allocation.bytes, payload);
    return allocation;
}

/// Release a history payload. Chunk-backed payloads return their slot to
/// the writer arena; independently allocated payloads (persistence replay,
/// control markers) are freed directly.
pub fn release(gpa: std.mem.Allocator, writer: *LocalWriter, payload: []u8, chunk: u32) void {
    if (chunk == sample_mod.no_history_chunk) {
        if (payload.len != 0) gpa.free(payload);
        return;
    }
    writer.history_arena.free(gpa, chunk);
}

/// Release the payloads of history samples that every matched reliable
/// reader has acknowledged. A VOLATILE writer never replays history to
/// late joiners and repairs only serve unacknowledged samples, so those
/// bytes are dead. The entries remain, preserving KEEP_ALL resource
/// accounting and the writer cache status. The participant mutex must be
/// held.
pub fn releaseAcknowledged(gpa: std.mem.Allocator, writer: *LocalWriter) void {
    if (!writer.qos.isReliable()) return;
    if (writer.qos.durability.kind != .volatile_) return;
    var through: i64 = writer.next_sn - 1;
    for (writer.matched.items) |reader| {
        if (!reader.reliable) continue;
        if (reader.acked_through < through) through = reader.acked_through;
    }
    if (through <= 0) return;
    var i = @max(writer.release_cursor, writer.history_head);
    while (i < writer.history.items.len) : (i += 1) {
        const sample = &writer.history.items[i];
        if (sample.sn.toI64() > through) break;
        if (sample.payload_released) continue;
        writer.inflight_bytes -|= sample.payload.len;
        release(gpa, writer, sample.payload, sample.history_chunk);
        sample.payload = &.{};
        sample.history_chunk = sample_mod.no_history_chunk;
        sample.payload_released = true;
        if (sample.inline_qos) |qos_bytes| gpa.free(qos_bytes);
        sample.inline_qos = null;
    }
    writer.release_cursor = i;
}

pub fn append(gpa: std.mem.Allocator, writer: *LocalWriter, sample: Sample) Error!void {
    try writer.history.ensureUnusedCapacity(gpa, 1);
    // Persist before publishing into history: a log failure aborts the
    // write while the caller still owns the sample slices.
    if (writer.persistence) |log| {
        if (!writer.replaying) log.append(sample) catch return error.PersistenceFailed;
    }
    writer.history.appendAssumeCapacity(sample);
    writer.inflight_bytes +|= sample.payload.len;
    const live_now: u64 = @intCast(writer.history.items.len - writer.history_head);
    if (live_now > writer.history_peak) writer.history_peak = live_now;
    const limit = depth(writer);
    while (writer.history.items.len - writer.history_head > limit) {
        const old = writer.history.items[writer.history_head];
        writer.inflight_bytes -|= old.payload.len;
        release(gpa, writer, old.payload, old.history_chunk);
        if (old.inline_qos) |qos_bytes| gpa.free(qos_bytes);
        writer.history_head += 1;
    }
    if (writer.release_cursor < writer.history_head) writer.release_cursor = writer.history_head;
    // Compact when at least half of the backing array is stale. This is
    // amortized O(1) per sample instead of an O(depth) shift per write.
    if (writer.history_head > 1024 and writer.history_head * 2 >= writer.history.items.len) {
        const old_head = writer.history_head;
        const live = writer.history.items.len - old_head;
        std.mem.copyForwards(Sample, writer.history.items[0..live], writer.history.items[old_head..]);
        writer.history.items.len = live;
        writer.history_head = 0;
        writer.release_cursor = if (writer.release_cursor > old_head) writer.release_cursor - old_head else 0;
    }
}

pub fn appendCopy(gpa: std.mem.Allocator, writer: *LocalWriter, sample: Sample, payload: []const u8, inline_qos: ?[]const u8) Error!void {
    const allocation = try copy(gpa, writer, payload);
    errdefer release(gpa, writer, allocation.bytes, allocation.chunk);
    const qos_copy = if (inline_qos) |bytes| try gpa.dupe(u8, bytes) else null;
    errdefer if (qos_copy) |bytes| gpa.free(bytes);
    var owned = sample;
    owned.payload = allocation.bytes;
    owned.inline_qos = qos_copy;
    owned.history_chunk = allocation.chunk;
    try append(gpa, writer, owned);
}
