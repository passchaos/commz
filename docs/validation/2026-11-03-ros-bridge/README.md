# commz ROS2 bridge validation — 2026-11-03

## Scope

This evidence covers the optional ROS2 bridge portion of milestone 6:

- `r2z` Context/Node/Publisher/Subscription construction
- commz payload <-> `std_msgs/msg/ByteMultiArray` mapping
- publish/take and pump between ROS and a commz topic

It also covers `std_srvs/srv/Trigger` send/serve/take through
`service_bridge.TriggerBridge`. It does **not** cover ROS actions, custom
message types, QoS translation, Zenoh, or non-ByteMultiArray/non-Trigger types.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test-ros -Dros=true --summary all
```

The build step sets `CYCLONEDDS_URI=` because the host environment points it at a
non-existent config file.

## Results

```text
Build Summary: 10/10 steps succeeded; 2/2 tests passed
+- run test commz-ros-tests 2 pass (2 total)
```

Default gates remain `97/97` (Debug/ReleaseSafe/ReleaseFast); the ROS test is an
additional optional target.

## What the test proves

- `publishRos("hello ros")` is received back through the bridge's ROS
  subscription.
- A commz sample (`hello commz`) is pumped to ROS and read back as a
  ByteMultiArray.
- A ROS message (`to commz`) is pumped into the commz topic and taken by a
  commz subscriber.
- A Trigger request is sent, served with `success=true/message="ok"`, and the
  typed response is taken by the client.

## Known limits

- Only `std_msgs/ByteMultiArray` is bridged.
- No ROS services, actions, custom message codegen, or QoS translation.
- Requires a ROS 2 installation and a working DDS discovery environment.
