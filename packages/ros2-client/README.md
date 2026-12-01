# ros2-client (Zig)

A ROS 2 client library for Zig, modeled on the Rust `ros2-client` crate
(0.11.1) and built on the in-tree [`ddsz`](../ddsz) DDS implementation.

## Status

Implemented:

- `Context` (domain participant, `ROS_DOMAIN_ID` helper), `Node` names and
  namespaces;
- typed `Publisher`/`Subscription` over ddsz's typed CDR path;
- ROS 2 QoS profiles (default, sensor data, services, rosout) mapped to ddsz
  QoS;
- ROS 2 topic/service name mangling (`rt/`, `rq/`, `rr/`) and type-name
  mangling (`pkg::msg::dds_::Name_`);
- ROS time types and `/rosout` logging;
- builtin `builtin_interfaces`, `std_msgs/Header`, `std_msgs/String` and
  `rcl_interfaces/Log` messages.

Verified against ROS 2 Humble `ros2 topic pub` / `ros2 topic echo` with
`rmw_cyclonedds_cpp` (see `examples/talker.zig` and `examples/listener.zig`).

Next: services, actions, parameters, graph introspection (`ros2 node/topic
list`) and `/clock` simulation.

## Example

```zig
const ros2 = @import("ros2_client");
const msg = ros2.msg;

var context = try ros2.Context.init(
    allocator,
    ros2.ContextOptions.fromEnvironment(init.minimal.environ),
);
defer context.deinit();

var node = try context.newNode(try ros2.NodeName.init("/", "talker"), .{});
defer node.deinit();

var publisher = try node.createPublisher(
    msg.std_msgs.msg.String,
    msg.std_msgs.msg.StringTypeName,
    "/chatter",
    ros2.qos.publisher_default.withDepth(10),
);
defer publisher.deinit();

try publisher.publish(.{ .data = .{ .value = "hello" } });
```

## Build and test

```sh
zig build
zig build test
zig build -Doptimize=ReleaseFast
```

The package depends on `../ddsz`; inside the commz monorepo the relative paths
resolve to `packages/ddsz`, `packages/vail` and `packages/vort`.

## Interop notes

- Topics map to DDS `rt/<name>`; services use `rq/<service>Request` and
  `rr/<service>Reply` with the `pkg::srv::dds_::Srv_Request_/Response_` types.
- The adapter uses ddsz's typed CDR (XCDR1) path; the wire payload matches the
  ROS 2 `std_msgs/msg/String` layout.
- CycloneDDS 0.10.5 currently logs
  `Invalid PublicationBuiltinTopicData (vendor 90.90): invalid qos/parameters`
  when it sees a ddsz publication, although data delivery works. ROS graph
  visibility under `rmw_cyclonedds_cpp` is still being investigated.
