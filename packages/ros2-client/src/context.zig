//! ROS 2 context: one ddsz DomainParticipant shared by the context's nodes.
const std = @import("std");
const ddsz = @import("ddsz");
const names = @import("names.zig");
const node_mod = @import("node.zig");

pub const ContextOptions = struct {
    /// ROS domain id. `null` uses 0; use `domainFromEnvironment` to honor
    /// `ROS_DOMAIN_ID` like the Rust ros2-client.
    domain_id: ?u32 = null,
    name: []const u8 = "ros2_client",
    interface_ip: [4]u8 = .{ 0, 0, 0, 0 },
    receive_buffer_bytes: u32 = 8 * 1024 * 1024,
    app_thread_data_poll: bool = true,

    pub fn domainFromEnvironment(environ: std.process.Environ) ?u32 {
        const text = environ.getPosix("ROS_DOMAIN_ID") orelse return null;
        const value = std.fmt.parseInt(u32, std.mem.trim(u8, text, " \t\r\n"), 10) catch return null;
        // RTPS ports are PB + DG*domain; domains above 232 overflow u16 ports.
        return if (value <= 232) value else null;
    }

    /// Options with `domain_id` taken from `ROS_DOMAIN_ID` when present.
    pub fn fromEnvironment(environ: std.process.Environ) ContextOptions {
        var options = ContextOptions{};
        options.domain_id = domainFromEnvironment(environ);
        return options;
    }
};

pub const Context = struct {
    allocator: std.mem.Allocator,
    participant: *ddsz.Participant,
    domain_id: u32,
    started: bool = false,

    pub fn init(allocator: std.mem.Allocator, options: ContextOptions) !Context {
        const domain = options.domain_id orelse 0;
        const participant = try allocator.create(ddsz.Participant);
        errdefer allocator.destroy(participant);
        participant.* = try ddsz.Participant.init(allocator, .{
            .domain_id = domain,
            .name = options.name,
            .interface_ip = options.interface_ip,
            .receive_buffer_bytes = options.receive_buffer_bytes,
            .app_thread_data_poll = options.app_thread_data_poll,
        });
        errdefer participant.deinit();
        try participant.start();
        return .{
            .allocator = allocator,
            .participant = participant,
            .domain_id = domain,
            .started = true,
        };
    }

    pub fn deinit(self: *Context) void {
        if (self.started) self.participant.stop();
        self.participant.deinit();
        self.allocator.destroy(self.participant);
        self.* = undefined;
    }

    pub fn newNode(self: *Context, node_name: names.NodeName, options: node_mod.NodeOptions) !node_mod.Node {
        return node_mod.Node.init(self, node_name, options);
    }

    /// Run one event-loop step (timers, discovery, blocking waits).
    pub fn step(self: *Context, timeout_ms: i32) !void {
        try self.participant.step(timeout_ms);
    }

    pub fn domainId(self: *const Context) u32 {
        return self.domain_id;
    }
};
