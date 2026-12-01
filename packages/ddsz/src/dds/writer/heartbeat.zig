//! Snapshot and serialize the reliable writer's heartbeat sequence range.
const types = @import("../../rtps/types.zig");

pub const Range = struct {
    first: types.SequenceNumber,
    last: types.SequenceNumber,
    initial_sn: i64 = 0,

    /// The participant mutex must be held while reading history and matches.
    pub fn fromWriter(writer: anytype, reader_guid: ?types.Guid) Range {
        const history = writer.historySlice();
        var result: Range = .{
            .first = if (history.len > 0) history[0].sn else types.SequenceNumber.fromI64(@max(writer.next_sn - 1, 1)),
            .last = types.SequenceNumber.fromI64(writer.next_sn - 1),
        };
        if (reader_guid) |guid| {
            for (writer.matched.items) |reader| {
                if (reader.guid.eql(guid)) {
                    result.initial_sn = reader.initial_heartbeat_sn;
                    break;
                }
            }
        }
        return result;
    }

    /// The writer send lock must be held. Both heartbeats share one datagram
    /// so packet loss cannot expose live history before the join baseline.
    pub fn append(
        self: Range,
        participant: anytype,
        builder: anytype,
        writer: anytype,
        prefix: types.GuidPrefix,
        reader_id: types.EntityId,
        liveliness: bool,
        protect: bool,
        comptime append_heartbeat: anytype,
    ) !void {
        // A volatile reader may skip everything through its first
        // heartbeat's lastSN. Establish the frozen join baseline first.
        if (self.initial_sn > 0 and !(self.first.toI64() == self.initial_sn and self.last.toI64() == self.initial_sn - 1)) {
            try append_heartbeat(participant, builder, writer, prefix, reader_id, writer.guid.entity, types.SequenceNumber.fromI64(self.initial_sn), types.SequenceNumber.fromI64(self.initial_sn - 1), false, protect);
        }
        try append_heartbeat(participant, builder, writer, prefix, reader_id, writer.guid.entity, self.first, self.last, liveliness, protect);
    }
};
