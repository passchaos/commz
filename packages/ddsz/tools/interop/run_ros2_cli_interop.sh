#!/usr/bin/env bash
# Exchange the real ROS 2 `sensor_msgs/msg/Imu` type with the ROS 2 CLI.
#
# This runs actual ROS 2 nodes (`ros2 topic echo` / `ros2 topic pub`) over
# their RMW implementation, using the ROS 2 DDS topic `rt/imu` and the mangled
# type name `sensor_msgs::msg::dds_::Imu_`. The default RMW is tested, plus
# FastDDS and CycloneDDS explicitly when they are installed. It complements
# run_ros2_msg_interop.sh, which drives CycloneDDS' C API directly.
set -euo pipefail
cd "$(dirname "$0")/../.."

DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}
ROS_PREFIX=${ROS_PREFIX:-/opt/ros/humble}
TOPIC=/imu
DDS_TOPIC=rt/imu

if ! command -v ros2 >/dev/null 2>&1; then
    echo "ROS 2 CLI not available; skipping"
    exit 0
fi

zig build >/dev/null

MSG='{header: {stamp: {sec: 1234, nanosec: 5678}, frame_id: imu_link}, orientation: {x: 0.1, y: 0.2, z: 0.3, w: 0.9}, orientation_covariance: [1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5, 9.5], angular_velocity: {x: 0.01, y: 0.02, z: 0.03}, angular_velocity_covariance: [10.5, 11.5, 12.5, 13.5, 14.5, 15.5, 16.5, 17.5, 18.5], linear_acceleration: {x: 1.1, y: 2.2, z: 3.3}, linear_acceleration_covariance: [20.5, 21.5, 22.5, 23.5, 24.5, 25.5, 26.5, 27.5, 28.5]}'

# check_echo_to_ddsz <label> <domain> [env assignments...]
check_echo_to_ddsz() {
    local label=$1 domain=$2
    shift 2
    echo "== [$label] ros2 topic echo <- ddsz publisher"
    env "$@" ROS_DOMAIN_ID="$domain" timeout 30 ros2 topic echo "$TOPIC" sensor_msgs/msg/Imu --once \
        >"/tmp/ros2_${label}_echo.log" 2>&1 &
    local echo_pid=$!
    sleep 4
    DDSZ_ROS2_TOPIC=$DDS_TOPIC ./zig-out/bin/ddsz-tool publish-ros2-imu "$domain" "$SECONDS_TO_RUN" \
        >"/tmp/ddsz_${label}_pub.log" 2>&1 || true
    wait $echo_pid || true
    cat "/tmp/ros2_${label}_echo.log"
    for field in "frame_id: imu_link" "w: 0.9" "- 9.5" "- 28.5"; do
        if ! grep -q -- "$field" "/tmp/ros2_${label}_echo.log"; then
            echo "[$label] ros2 topic echo interop: FAIL (missing '$field')"
            exit 1
        fi
    done
    echo "[$label] ros2 topic echo interop: PASS"
}

# check_pub_to_ddsz <label> <domain> [env assignments...]
check_pub_to_ddsz() {
    local label=$1 domain=$2
    shift 2
    echo "== [$label] ddsz subscriber <- ros2 topic pub"
    DDSZ_ROS2_TOPIC=$DDS_TOPIC ./zig-out/bin/ddsz-tool subscribe-ros2-imu "$domain" "$SECONDS_TO_RUN" \
        >"/tmp/ddsz_${label}_sub.log" 2>&1 &
    local sub_pid=$!
    sleep 2
    env "$@" ROS_DOMAIN_ID="$domain" timeout "$SECONDS_TO_RUN" \
        ros2 topic pub -r 10 "$TOPIC" sensor_msgs/msg/Imu "$MSG" \
        >"/tmp/ros2_${label}_pub.log" 2>&1 || true
    wait $sub_pid || true
    tail -1 "/tmp/ros2_${label}_pub.log"
    cat "/tmp/ddsz_${label}_sub.log"
    if ! grep -q "ros2-imu sub received=[1-9].*wrong=0" "/tmp/ddsz_${label}_sub.log"; then
        echo "[$label] ddsz ROS 2 CLI subscriber interop: FAIL"
        exit 1
    fi
    echo "[$label] ddsz ROS 2 CLI subscriber interop: PASS"
}

run_rmw() {
    local label=$1 domain=$2
    shift 2
    check_echo_to_ddsz "$label" "$domain" "$@"
    check_pub_to_ddsz "$label" "$domain" "$@"
}

run_rmw default "$DOMAIN"
if [ -f "$ROS_PREFIX/lib/librmw_fastrtps_cpp.so" ]; then
    run_rmw fastdds "$((DOMAIN + 1))" RMW_IMPLEMENTATION=rmw_fastrtps_cpp
fi
if [ -f "$ROS_PREFIX/lib/librmw_cyclonedds_cpp.so" ]; then
    run_rmw cyclonedds "$((DOMAIN + 2))" RMW_IMPLEMENTATION=rmw_cyclonedds_cpp
fi
