//! ROS2 service bridge for `std_srvs/srv/Trigger`. Built only with `-Dros=true`.

const std = @import("std");
const r2z = @import("r2z");

pub const Error = r2z.RclError || r2z.RmwError || std.mem.Allocator.Error || error{PayloadTooLarge};

pub const TriggerBridge = struct {
    allocator: std.mem.Allocator,
    context: r2z.Context,
    node: r2z.Node,
    service: r2z.Service,
    client: r2z.Client,

    pub fn init(
        allocator: std.mem.Allocator,
        service_name: [:0]const u8,
        node_name: [:0]const u8,
    ) Error!*TriggerBridge {
        const bridge = try allocator.create(TriggerBridge);
        errdefer allocator.destroy(bridge);

        bridge.context = try r2z.Context.initDefault();
        errdefer bridge.context.deinit();
        bridge.node = try r2z.Node.init(&bridge.context, node_name, "");
        errdefer bridge.node.deinit();
        bridge.service = try bridge.node.createService(r2z.stdTriggerServiceTypeSupport(), service_name);
        errdefer bridge.service.deinit();
        bridge.client = try bridge.node.createClient(r2z.stdTriggerServiceTypeSupport(), service_name);
        bridge.allocator = allocator;
        return bridge;
    }

    pub fn deinit(self: *TriggerBridge) void {
        self.client.deinit();
        self.service.deinit();
        self.node.deinit();
        self.context.deinit();
        self.allocator.destroy(self);
    }

    pub fn sendRequest(self: *TriggerBridge) Error!void {
        var request = try r2z.TriggerRequest.init();
        defer request.deinit();
        _ = try self.client.sendRequest(&request);
    }

    /// Take one pending request and answer with `success=true, message="ok"`.
    pub fn serveOnce(self: *TriggerBridge) Error!bool {
        var request = try r2z.TriggerRequest.init();
        defer request.deinit();
        var header = (try self.service.takeRequest(&request)) orelse return false;
        var response = try r2z.TriggerResponse.initWith(true, "ok");
        defer response.deinit();
        try self.service.sendResponse(&header, &response);
        return true;
    }

    /// Take one response into `out`; returns success flag, or null if none.
    pub fn takeResponse(self: *TriggerBridge, out: []u8, written: *usize) Error!?bool {
        var response = try r2z.TriggerResponse.init();
        defer response.deinit();
        if ((try self.client.takeResponse(&response)) == null) return null;
        const message = response.message();
        if (message.len > out.len) return error.PayloadTooLarge;
        @memcpy(out[0..message.len], message);
        written.* = message.len;
        return response.success();
    }
};
