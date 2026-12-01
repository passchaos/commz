//! Serve example_interfaces/AddTwoInts on /add_two_ints, like the ROS 2 demo.
const std = @import("std");
const ros2 = @import("ros2_client");

const Request = struct {
    a: i64 = 0,
    b: i64 = 0,
};
const Response = struct {
    sum: i64 = 0,
};

const add_two_ints = ros2.ServiceTypeName{
    .package = "example_interfaces",
    .name = "AddTwoInts",
};

fn handle(_: ?*anyopaque, request: *const Request) Response {
    std.debug.print("request: {d} + {d}\n", .{ request.a, request.b });
    return .{ .sum = request.a + request.b };
}

fn mappingFromEnvironment(environ: std.process.Environ) ros2.ServiceMapping {
    const text = environ.getPosix("ROS2_SERVICE_MAPPING") orelse return .auto;
    if (std.mem.eql(u8, text, "cyclone") or std.mem.eql(u8, text, "cyclonedds")) return .cyclone;
    if (std.mem.eql(u8, text, "basic")) return .basic;
    if (std.mem.eql(u8, text, "enhanced")) return .enhanced;
    return .auto;
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    var context = try ros2.Context.init(
        allocator,
        ros2.ContextOptions.fromEnvironment(init.minimal.environ),
    );
    defer context.deinit();

    var node = try context.newNode(try ros2.NodeName.init("/", "add_two_ints_server"), .{});
    defer node.deinit();

    // `auto` detects the client mapping (Fast DDS enhanced or CycloneDDS) per
    // request; DDS-RPC basic must be selected explicitly on both ends.
    var server = try node.createServer(Request, Response, "/add_two_ints", add_two_ints, .{
        .mapping = mappingFromEnvironment(init.minimal.environ),
    });
    defer server.deinit();

    try node.log(.info, "add_two_ints_server started");
    std.debug.print("add_two_ints_server: serving on /add_two_ints (domain {d})\n", .{context.domainId()});

    while (true) {
        _ = try server.serve(1000, null, handle);
    }
}
