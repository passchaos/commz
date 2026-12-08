const ros2 = @import("ros2_client");
const qos = @import("../qos.zig");
const DdsRawState = @import("dds.zig").RawState;
const dds_vtable = @import("dds.zig").vtable;
const std = @import("std");
const api = @import("../api.zig");
const Options = api.Options;
const TopicSpec = api.TopicSpec;
const RawTopic = api.RawTopic;
const Received = api.Received;

pub const Backend = struct {
    allocator: std.mem.Allocator,
    context: *ros2.Context,
    node: *ros2.Node,

    pub fn init(allocator: std.mem.Allocator, options: Options) !Backend {
        const context = try allocator.create(ros2.Context);
        errdefer allocator.destroy(context);
        context.* = try ros2.Context.init(allocator, .{
            .domain_id = options.domain_id,
            .name = options.node_name,
            .interface_ip = options.interface_ip,
            .receive_buffer_bytes = options.receive_buffer_bytes,
            .local_ipc = options.ros2_local_ipc,
            .start_reactor = options.start_reactor,
            .app_thread_data_poll = options.app_thread_data_poll,
            .local_ipc_registry_dir = options.local_ipc_options.registry_dir,
            .local_ipc_max_payload = options.local_ipc_options.max_payload,
            .local_ipc_block_budget = options.local_ipc_options.block_budget,
            .local_ipc_total_budget = options.local_ipc_options.total_budget,
            .local_ipc_zero_copy_threshold = options.local_ipc_options.zero_copy_threshold,
            .local_ipc_lean = options.local_ipc_options.lean,
            .local_ipc_grow = options.local_ipc_options.grow,
        });
        errdefer context.deinit();
        const node = try allocator.create(ros2.Node);
        errdefer allocator.destroy(node);
        node.* = try context.newNode(
            try ros2.NodeName.init(options.node_namespace, options.node_name),
            .{
                .enable_rosout = false,
                .start_parameter_services = false,
                .enable_clock = false,
            },
        );
        return .{ .allocator = allocator, .context = context, .node = node };
    }

    pub fn deinit(self: *Backend) void {
        self.node.deinit();
        self.allocator.destroy(self.node);
        self.context.deinit();
        self.allocator.destroy(self.context);
    }

    pub fn createRawTopic(self: *Backend, allocator: std.mem.Allocator, spec: TopicSpec) !RawTopic {
        const allocator_ = self.context.allocator;
        const topic_name = try ros2TopicName(allocator_, spec.name);
        defer allocator_.free(topic_name);
        const participant = self.context.participant;
        const writer = try participant.createWriter(topic_name, spec.type_name, .{
            .qos = qos.writer(spec.qos),
        });
        errdefer participant.destroyWriter(writer);
        const reader = try participant.createReader(topic_name, spec.type_name, .{
            .qos = qos.reader(spec.qos),
        });
        errdefer participant.destroyReader(reader);

        const state = try allocator.create(DdsRawState);
        errdefer allocator.destroy(state);
        state.* = .{
            .allocator = allocator,
            .participant = participant,
            .writer = writer,
            .reader = reader,
        };
        return .{ .ctx = state, .vtable = &dds_vtable };
    }
};

fn ros2TopicName(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const trimmed = if (name.len != 0 and name[0] == '/') name[1..] else name;
    return std.fmt.allocPrint(allocator, "rt/{s}", .{trimmed});
}
