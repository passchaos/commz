# ros2-client (Zig)

A ROS 2 client library for Zig, modeled on the Rust `ros2-client` crate
(0.11.1) and built on the in-tree [`ddsz`](../ddsz) DDS implementation.

## Status

Implemented:

- `Context` (domain participant, `ROS_DOMAIN_ID` helper), `Node` names and
  namespaces;
- typed `Publisher`/`Subscription` over ddsz's typed CDR path, plus
  `takeWithInfo` / `takeAllocWithInfo` returning `MessageInfo` (source
  timestamp, sequence number, publisher GID, related request id);
- typed service `Client`/`Server` with the three ROS 2 wire mappings:
  `enhanced` (Fast DDS, bare body plus `related_sample_identity`), `cyclone`
  (CycloneDDS `{guid, seq}` header) and `basic` (DDS-RPC headers); servers
  default to `auto` mapping detection;
- local graph introspection: `Context.nodeNames`, `Context.topics`,
  `Node.publisherCount` / `subscriptionCount`, merging local endpoints with
  remote SEDP discoveries;
- `ros_discovery_info` publishing and subscription: local node/endpoint GIDs
  are advertised so `ros2 node list`, `ros2 node info` and `ros2 param` see
  Zig nodes, and remote node names are merged into `Context.nodeNames`;
- ROS 2 parameters: an owned per-node store (`declareParameter`,
  `setParameter`, `getParameter`, `undeclareParameter`, `listParameters`),
  parameters declared through `NodeOptions.declared_parameters`,
  `/parameter_events` publishing and the six standard parameter services
  (`get_parameters`, `get_parameter_types`, `set_parameters`,
  `set_parameters_atomically`, `list_parameters`, `describe_parameters`)
  served through `Node.spinOnce`;
- ROS 2 actions: `action.Client` / `action.Server` with generated action
  service types (`SendGoal`, `GetResult`), `action_msgs/CancelGoal`,
  feedback and transient-local goal status topics, and goal/cancel/result
  operations;
- `/clock` simulation time: a `rosgraph_msgs/Clock` subscription, `simTime`,
  `pollClock` and `Node.timeNow` honoring the `use_sim_time` parameter;
- `ros2-msg-gen`: direct ROS 2 `.msg` / `.srv` / `.action` to Zig type
  generation (`check`, `list`, `generate`), package dependency resolution and
  ddsz-compatible CDR types, modeled on the Rust `ros-msg-rs` toolchain;
- single-threaded context mode (`ContextOptions.start_reactor = false`) for
  event loops that drive `Context.step` themselves;
- ROS 2 QoS profiles (default, sensor data, services, rosout, parameter
  events, action status) mapped to ddsz QoS;
- ROS 2 topic/service name mangling (`rt/`, `rq/`, `rr/`) and type-name
  mangling (`pkg::msg::dds_::Name_`);
- ROS time types, `/rosout` publishing and optional `/rosout` reading
  (`Node.takeLog` with `NodeOptions.enable_rosout_reading`);
- builtin `builtin_interfaces`, `std_msgs/Header`, `std_msgs/String`,
  `rcl_interfaces/Log`, the `rcl_interfaces` parameter messages and the
  `action_msgs` / `unique_identifier_msgs` action messages.

Verified against ROS 2 Humble:

- `ros2 topic pub` / `ros2 topic echo` with `rmw_cyclonedds_cpp`
  (`examples/talker.zig`, `examples/listener.zig`);
- `ros2 service call /add_two_ints` against `examples/add_two_ints_server.zig`
  with both `rmw_cyclonedds_cpp` and `rmw_fastrtps_cpp`;
- `examples/add_two_ints_client.zig` against an `rclpy` service server with
  both `rmw_cyclonedds_cpp` (cyclone mapping) and `rmw_fastrtps_cpp` (enhanced
  mapping);
- `ros2 service call /parameter_node/{get,set,list,describe}_parameters`
  against `examples/parameter_node.zig` with both `rmw_cyclonedds_cpp` and
  `rmw_fastrtps_cpp`. `ros2 param` itself additionally needs
  `ros_discovery_info` graph announcements, which are not implemented yet;
- `ros2 action list`, `ros2 action send_goal` and
  `ros2 action send_goal --feedback /fibonacci example_interfaces/action/Fibonacci`
  against `examples/fibonacci_action_server.zig`;
- `examples/fibonacci_action_client.zig` against an `rclpy` Fibonacci action
  server, and an `rclpy` action client against the Zig action server, with
  both `rmw_cyclonedds_cpp` and `rmw_fastrtps_cpp`;
- `ros2 topic pub /clock rosgraph_msgs/msg/Clock` against
  `examples/sim_time_listener.zig`, which reports simulated time through
  `Node.timeNow`;
- `ros2 node list`, `ros2 node info /parameter_node`, and
  `ros2 param list/get/set /parameter_node` against
  `examples/parameter_node.zig` with `rmw_cyclonedds_cpp`.

Future refinements: graph event streams, user-created endpoint GIDs in
`ros2 node info`, Iron+ 16-byte GIDs and lease-based remote node expiry.

## Pub/sub example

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

## Service example

```zig
const AddTwoInts = ros2.ServiceTypeName{
    .package = "example_interfaces",
    .name = "AddTwoInts",
};

const Request = struct { a: i64 = 0, b: i64 = 0 };
const Response = struct { sum: i64 = 0 };

var server = try node.createServer(Request, Response, "/add_two_ints", AddTwoInts, .{});
defer server.deinit();

// Serve one request with a 1s poll timeout.
_ = try server.serve(1000, null, struct {
    fn handle(_: ?*anyopaque, request: *const Request) Response {
        return .{ .sum = request.a + request.b };
    }
}.handle);
```

```zig
var client = try node.createClient(
    Request,
    Response,
    "/add_two_ints",
    AddTwoInts,
    .{ .mapping = .cyclone }, // use .enhanced for Fast DDS
);
defer client.deinit();
const response = try client.call(.{ .a = 2, .b = 3 }, 5000);
```

## Parameter example

```zig
var node = try context.newNode(try ros2.NodeName.init("/", "parameter_node"), .{});
defer node.deinit();

try node.declareParameter("gain", .{ .double = 1.5 });
try node.declareParameter("label", .{ .string = "zig" });

while (true) {
    try node.spinOnce(1000); // serves the six parameter services
}
```

## Action example

```zig
const FibonacciGoal = struct { order: i32 = 0 };
const FibonacciResult = struct { sequence: []const i32 = &.{} };
const FibonacciFeedback = struct { sequence: []const i32 = &.{} };
const Fibonacci = ros2.ActionTypeName{ .package = "example_interfaces", .name = "Fibonacci" };

var server = try ros2.action.Server(FibonacciGoal, FibonacciResult, FibonacciFeedback, Fibonacci)
    .init(&node, "/fibonacci", .{});
defer server.deinit();

if (try server.receiveGoal()) |goal| {
    try server.sendGoalResponse(goal.request_id, true);
    try server.publishFeedback(goal.goal_id, .{ .sequence = &.{ 0, 1, 1 } });
    // Wait for the client's result request, then:
    // try server.sendResult(request.request_id, ros2.action.GoalStatusEnum.succeeded, result);
}
```

## Generating Zig types from ROS `.msg` / `.srv` / `.action`

`ros2-msg-gen` parses ROS 2 interface definitions directly; no IDL conversion
step is needed:

```sh
zig build msg-gen

# Parse and validate a package tree (dependencies resolved from the ROS install)
./zig-out/bin/ros2-msg-gen check \
  --interface-dir ~/ros_ws/src \
  --dependency-dir /opt/ros/humble/share

# List every discovered type
./zig-out/bin/ros2-msg-gen list \
  --interface-dir ~/ros_ws/src \
  --dependency-dir /opt/ros/humble/share

# Generate one Zig file
./zig-out/bin/ros2-msg-gen generate \
  --interface-dir ~/ros_ws/src \
  --dependency-dir /opt/ros/humble/share \
  --out src/ros_msgs.zig
```

The interface directory layout is the standard ROS 2 one:
`<package>/msg/*.msg`, `<package>/srv/*.srv`, `<package>/action/*.action`.
Dependencies are searched in `--dependency-dir` (for example
`/opt/ros/humble/share`).

Generated types import `ddsz` and use its CDR-compatible field types:

- `string` → `ddsz.cdr.Str`; `string<=N` → `ddsz.cdr.BoundedStr(N)`
- `wstring` → `ddsz.cdr.WStr`; `wstring<=N` → `ddsz.cdr.BoundedWStr(N)`
- `T[]` → `[]const T`; `T[<=N]` → `ddsz.Sequence(T, N)`; `T[N]` → `[N]T`
- `time` / `duration` → `builtin_interfaces.msg.Time` / `Duration`
- bare `Header` → `std_msgs.msg.Header`

Each message gets a `<Name>TypeName` constant. Services get
`<Name>_Request` / `<Name>_Response` plus a marker with `Request`/`Response`
aliases; actions are expanded into `Goal`, `Result`, `Feedback`, `SendGoal`,
`GetResult` and `FeedbackMessage` types plus a marker with all aliases.
Constants and `.msg` field defaults are preserved.

`--allow-unresolved` downgrades references to types defined only in `.idl`
files to warnings; this is used by `tools/msg_gen/check_ros2_msgs.sh`, which
checks every standard ROS 2 Humble interface (301 messages, 65 services,
13 actions, 535 generated message types).

## Same-host shared-memory acceleration

`ContextOptions.local_ipc = true` (on both peers, sharing
`local_ipc_registry_dir`) routes same-host typed traffic through ddsz's
shared-memory fast path instead of UDP loopback:

- typed `Publisher.publish` serializes directly into a shared-memory loan
  when the generated type advertises a maximum size, so the transport does not
  copy the payload (falling back to the normal path for keyed writes, content
  filters, explicit timestamps/related identity, or when the sample does not
  fit a block);
- payloads at or above 4 KiB are queued zero-copy on the receive side;
  `takeLoan` returns slices into the shared block while `take`/`takeAlloc`
  copy once.

Both processes must enable the option; remote (cross-host) peers keep normal
RTPS. See `../ddsz/bench/RESULTS.md` for measured throughput and latency.

## Build and test

```sh
zig build
zig build test          # unit tests plus two-context integration tests
zig build -Doptimize=ReleaseFast
```

The package depends on `../ddsz`; inside the commz monorepo the relative paths
resolve to `packages/ddsz`, `packages/vail` and `packages/vort`.

## Interop notes

- Topics map to DDS `rt/<name>`; services use `rq/<service>Request` and
  `rr/<service>Reply` with the `pkg::srv::dds_::Srv_Request_/Response_` types.
- The adapter uses ddsz's typed CDR (XCDR1) path; the wire payload matches the
  ROS 2 message layouts.
- `ServiceMapping.enhanced` is the Fast DDS / RMW enhanced mapping;
  `ServiceMapping.cyclone` is the CycloneDDS mapping. Servers default to
  `auto`, which detects enhanced versus cyclone per request. DDS-RPC `basic`
  must be selected explicitly on both ends.
- CycloneDDS 0.10.5 currently logs
  `Invalid PublicationBuiltinTopicData (vendor 90.90): invalid qos/parameters`
  when it sees a ddsz publication, although data delivery and service calls
  work. ROS graph visibility of remote nodes still needs `ros_discovery_info`;
  local nodes and topics are reported by `Context.nodeNames` / `topics`.
