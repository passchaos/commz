# commz ROS2 bridge validation — 2026-11-03

## Scope

This evidence covers the optional ROS2 bridge portion of milestone 6:

- `r2z` Context/Node/Publisher/Subscription construction
- commz payload <-> `std_msgs/msg/ByteMultiArray` mapping
- publish/take and pump between ROS and a commz topic

It does **not** cover ROS services/actions, custom message types, QoS
translation, Zenoh, or non-ByteMultiArray payloads.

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
Build Summary: 10/10 steps succeeded; 1/1 tests passed
+- run test commz-ros-tests 1 pass (1 total)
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

## Known limits

- Only `std_msgs/ByteMultiArray` is bridged.
- No ROS services, actions, custom message codegen, or QoS translation.
- Requires a ROS 2 installation and a working DDS discovery environment.
