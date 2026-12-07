//! Reusable per-writer delivery targets. The participant mutex is held.
const std = @import("std");
const LocalReader = @import("../reader.zig").LocalReader;
const EndpointRecord = @import("../endpoint_record.zig").EndpointRecord;
const qos = @import("../qos.zig");

fn matches(reader: *LocalReader, endpoint: *EndpointRecord, writer_qos: qos.WriterQos) bool {
    if (!reader.isEnabled()) return false;
    if (!std.mem.eql(u8, reader.topic_name, endpoint.topic_name)) return false;
    if (!qos.writersMatch(writer_qos, reader.qos)) return false;
    // Matching already resolved type consistency and assignability.
    for (reader.matched.items) |writer| if (writer.guid.eql(endpoint.guid)) return true;
    return false;
}

/// Stable or shrinking match sets reuse their allocation. A failed growth
/// exposes no stale reader pointers and lets the caller retry the rebuild.
pub fn rebuild(endpoint: *EndpointRecord, readers: []*LocalReader, allocator: std.mem.Allocator) bool {
    if (endpoint.delivery_storage.capacity == 0 and endpoint.delivery_readers.len != 0) {
        endpoint.delivery_storage = .{ .items = endpoint.delivery_readers, .capacity = endpoint.delivery_readers.len };
    }
    endpoint.delivery_readers = &.{};
    endpoint.delivery_reliable = 0;
    endpoint.delivery_storage.clearRetainingCapacity();
    if (endpoint.kind != .writer) {
        endpoint.delivery_storage.deinit(allocator);
        endpoint.delivery_storage = .empty;
        return true;
    }
    const writer_qos: qos.WriterQos = .{
        .reliability = .{ .kind = endpoint.reliability },
        .durability = .{ .kind = endpoint.durability },
        .partition = endpoint.partition,
        .deadline = endpoint.deadline,
        .latency_budget = endpoint.latency_budget,
        .liveliness = endpoint.liveliness,
        .ownership = endpoint.ownership,
        .destination_order = endpoint.destination_order,
        .presentation = endpoint.presentation,
        .disable_positive_acks = endpoint.disable_positive_acks,
    };
    var count: usize = 0;
    for (readers) |reader| if (matches(reader, endpoint, writer_qos)) {
        count += 1;
    };
    if (count == 0) {
        endpoint.delivery_storage.deinit(allocator);
        endpoint.delivery_storage = .empty;
        return true;
    }
    endpoint.delivery_storage.ensureTotalCapacityPrecise(allocator, count) catch return false;
    for (readers) |reader| {
        if (!matches(reader, endpoint, writer_qos)) continue;
        endpoint.delivery_storage.appendAssumeCapacity(reader);
        if (reader.qos.isReliable()) endpoint.delivery_reliable += 1;
    }
    endpoint.delivery_readers = endpoint.delivery_storage.items;
    return true;
}
