//! Native endpoint membership. All operations run under the bus mutex.

pub fn registerWriterLocked(bus: anytype, entry: anytype, writer: anytype) void {
    if (writer.bus_entry != null) return;
    entry.writers.append(bus.allocator, writer) catch {
        // Only registered writers can publish natively. Preserve the live
        // membership and its queued data; this writer uses ordinary fallback.
        return;
    };
    writer.bus_entry = entry;
    entry.writer_count = @intCast(entry.writers.items.len);
    if (bus.lean and entry.writer_count > 1) entry.degraded = true;
}

pub fn unregisterWriterLocked(entry: anytype, writer: anytype) void {
    const registered = writer.bus_entry orelse return;
    if (registered != @as(*anyopaque, @ptrCast(entry))) return;
    writer.bus_entry = null;
    for (entry.writers.items, 0..) |candidate, index| {
        if (candidate != writer) continue;
        _ = entry.writers.swapRemove(index);
        break;
    }
    entry.writer_count = @intCast(entry.writers.items.len);
}

/// Return true only when removing this reader emptied the native membership.
pub fn unregisterReaderLocked(bus: anytype, entry: anytype, reader: anytype) bool {
    for (entry.reader_slots.items, 0..) |*slot, index| {
        if (slot.reader != reader) continue;
        slot.subscriber.deinit();
        _ = entry.reader_slots.swapRemove(index);
        reader.bus_slot_entry = null;
        if (index < entry.reader_slots.items.len) entry.reader_slots.items[index].reader.bus_slot_index = @intCast(index);
        if (entry.reader_slots.items.len == 0) {
            // Preserve the existing no-replay rule until safe recovery can
            // replace or reset a generation without invalidating live views.
            if (bus.lean) entry.degraded = true;
            return true;
        }
        return false;
    }
    return false;
}
