#!/usr/bin/env bash
# Exchange the real ROS 2 `sensor_msgs/msg/Imu` type with CycloneDDS.
#
# ddsz-idlc compiles the ROS 2 IDL to Zig with ROS 2 DDS type names
# (`sensor_msgs::msg::dds_::Imu_`); CycloneDDS `idlc` compiles the same IDL to
# C, and the root descriptor name is rewritten to the same ROS 2 name. This
# checks nested structs, strings, fixed arrays, `@default` values, the
# generated TypeObjects and the ROS 2 type-name convention end to end.
#
# Regenerate the checked-in Zig type with:
#   ./zig-out/bin/ddsz-idlc --ros2 -I /opt/ros/humble/share \
#       /opt/ros/humble/share/sensor_msgs/msg/Imu.idl \
#       -o tools/interop/ros2_msg/imu.zig
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
ROS_PREFIX=${ROS_PREFIX:-/opt/ros/humble}
IDLC=${IDLC:-$ROS_PREFIX/bin/idlc}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}
FIXTURES=tools/interop/ros2_msg
GEN=/tmp/ddsz_ros2_msg

zig build >/dev/null

rm -rf "$GEN"
for spec in \
    builtin_interfaces/msg/Time \
    geometry_msgs/msg/Vector3 \
    geometry_msgs/msg/Quaternion \
    std_msgs/msg/Header \
    sensor_msgs/msg/Imu; do
    dir="$GEN/$(dirname "$spec")"
    mkdir -p "$dir"
    (cd "$dir" && "$IDLC" -I "$ROS_PREFIX/share" "$ROS_PREFIX/share/$spec.idl" >/dev/null 2>&1)
done

# rosidl generates a `dds_` sub-module with a trailing underscore on the type
# name; rewrite the root descriptor so CycloneDDS advertises the same ROS 2
# type name as the ddsz side.
sed -i 's/"sensor_msgs::msg::Imu"/"sensor_msgs::msg::dds_::Imu_"/' \
    "$GEN/sensor_msgs/msg/Imu.c"

for f in imu_pub imu_sub; do
    $CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$GEN" \
        "$FIXTURES/$f.c" "$GEN"/*/msg/*.c \
        -L"$CYCLONEDDS_PREFIX/lib" -lddsc -lm -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
        -o "/tmp/cyclone_$f"
done

echo "== CycloneDDS subscriber <- ddsz publisher =="
/tmp/cyclone_imu_sub ddsz/ros2_imu "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_imu_sub.log 2>&1 &
SUB_PID=$!
sleep 1
./zig-out/bin/ddsz-tool publish-ros2-imu "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_imu_pub.log 2>&1 || true
wait $SUB_PID || true
cat /tmp/ddsz_imu_pub.log /tmp/cyclone_imu_sub.log
if ! grep -q "ROS2_IMU_SUB received=[1-9].*wrong=0" /tmp/cyclone_imu_sub.log; then
    echo "CycloneDDS ROS 2 Imu subscriber interop: FAIL"
    exit 1
fi
echo "CycloneDDS ROS 2 Imu subscriber interop: PASS"

echo "== ddsz subscriber <- CycloneDDS publisher =="
./zig-out/bin/ddsz-tool subscribe-ros2-imu "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_imu_sub.log 2>&1 &
SUB_PID=$!
sleep 1
/tmp/cyclone_imu_pub ddsz/ros2_imu "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_imu_pub.log 2>&1 || true
wait $SUB_PID || true
cat /tmp/cyclone_imu_pub.log /tmp/ddsz_imu_sub.log
if ! grep -q "ros2-imu sub received=[1-9].*wrong=0" /tmp/ddsz_imu_sub.log; then
    echo "ddsz ROS 2 Imu subscriber interop: FAIL"
    exit 1
fi
echo "ddsz ROS 2 Imu subscriber interop: PASS"
