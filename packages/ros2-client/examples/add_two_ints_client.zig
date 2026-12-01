//! Call example_interfaces/AddTwoInts on /add_two_ints.
//!
//! Set `ROS2_SERVICE_MAPPING=cyclone` to talk to `rmw_cyclonedds_cpp`; the
//! default `enhanced` mapping matches Fast DDS and the ROS 2 enhanced
//! service mapping.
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

fn mappingFromEnvironment(environ: std.process.Environ) ros2.ServiceMapping {
    const text = environ.getPosix("ROS2_SERVICE_MAPPING") orelse return .enhanced;
    if (std.mem.eql(u8, text, "cyclone") or std.mem.eql(u8, text, "cyclonedds")) return .cyclone;
    if (std.mem.eql(u8, text, "basic")) return .basic;
    return .enhanced;
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.smp_allocator;
    var context = try ros2.Context.init(
        allocator,
        ros2.ContextOptions.fromEnvironment(init.minimal.environ),
    );
    defer context.deinit();

    var node = try context.newNode(try ros2.NodeName.init("/", "add_two_ints_client"), .{});
    defer node.deinit();

    const mapping = mappingFromEnvironment(init.minimal.environ);
    var client = try node.createClient(
        Request,
        Response,
        "/add_two_ints",
        add_two_ints,
        .{ .mapping = mapping },
    );
    defer client.deinit();

    std.debug.print("add_two_ints_client: calling with {s} mapping\n", .{@tagName(mapping)});
    const response = try client.call(.{ .a = 2, .b = 3 }, 5000);
    std.debug.print("result: 2 + 3 = {d}\n", .{response.sum});
}
