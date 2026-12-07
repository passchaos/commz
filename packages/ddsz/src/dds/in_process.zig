//! Endpoint views for delivery within one participant.
const types = @import("../rtps/types.zig");
const EndpointRecord = @import("endpoint_record.zig").EndpointRecord;

pub fn syncWriter(endpoint: *EndpointRecord, writer: anytype) void {
    const rx = endpoint.rx;
    const readers = endpoint.delivery_readers;
    const reliable = endpoint.delivery_reliable;
    endpoint.* = writerEndpoint(writer);
    endpoint.rx = rx;
    if (rx) |state| state.reliable = writer.qos.isReliable();
    endpoint.delivery_readers = readers;
    endpoint.delivery_reliable = reliable;
}

pub fn writerEndpoint(writer: anytype) EndpointRecord {
    const q = writer.qos;
    return .{
        .in_process = true,
        .local_next_sn = writer.next_sn,
        .guid = writer.guid,
        .participant_guid = types.Guid.init(writer.guid.prefix, types.EntityId.participant),
        .kind = .writer,
        .topic_name = writer.topic_name,
        .type_name = writer.type_name,
        .partition = writer.partition,
        .reliability = q.reliability.kind,
        .durability = q.durability.kind,
        .history_depth = q.history.depth,
        .deadline = q.deadline,
        .latency_budget = q.latency_budget,
        .lifespan = q.lifespan,
        .presentation = q.presentation,
        .ownership = q.ownership,
        .ownership_strength = q.ownership_strength,
        .destination_order = q.destination_order,
        .liveliness = q.liveliness,
        .disable_positive_acks = q.disable_positive_acks,
        .type_information = writer.type_information,
        .type_hash = writer.type_hash,
        .type_scc_length = writer.type_scc_length,
        .type_scc_index = writer.type_scc_index,
        .data_representations = .{ q.data_representation, 0, 0, 0 },
        .data_representation_count = 1,
        .unicast = types.Locator.udpV4(writer.participant.local_ip, writer.participant.ports.unicast_user),
    };
}

pub fn readerEndpoint(reader: anytype) EndpointRecord {
    const q = reader.qos;
    return .{
        .in_process = true,
        .guid = reader.guid,
        .participant_guid = types.Guid.init(reader.guid.prefix, types.EntityId.participant),
        .kind = .reader,
        .topic_name = reader.topic_name,
        .type_name = reader.type_name,
        .partition = reader.partition,
        .reliability = q.reliability.kind,
        .durability = q.durability.kind,
        .history_depth = q.history.depth,
        .deadline = q.deadline,
        .latency_budget = q.latency_budget,
        .presentation = q.presentation,
        .ownership = q.ownership,
        .destination_order = q.destination_order,
        .liveliness = q.liveliness,
        .disable_positive_acks = q.disable_positive_acks,
        .type_consistency = q.type_consistency,
        .type_information = reader.type_information,
        .type_hash = reader.type_hash,
        .type_scc_length = reader.type_scc_length,
        .type_scc_index = reader.type_scc_index,
        .data_representations = .{ q.data_representation, 0, 0, 0 },
        .data_representation_count = 1,
        .unicast = types.Locator.udpV4(reader.participant.local_ip, reader.participant.ports.unicast_user),
    };
}
