#!/usr/bin/env bash
# Verify ROS 2 service interop in both directions with both Humble RMWs.
#
# ROS 2 services are RMW-specific on the wire: rmw_fastrtps_cpp serializes the
# bare request/response and correlates through related_sample_identity, while
# rmw_cyclonedds_cpp prefixes a 16-byte {guid, seq} header. ddsz supports both;
# the client selects the dialect and the server detects it per request.
#
# Usage: run_ros2_service_interop.sh [base_domain]
set -euo pipefail
cd "$(dirname "$0")/../.."

DOMAIN=${1:-0}
ROS_SETUP=${ROS_SETUP:-/opt/ros/humble/setup.bash}
FIXTURE=tools/interop/ros2_service/add_two_ints_server.py
DDSZ=./zig-out/bin/ddsz-tool

if [ "${DDSZ_SKIP_BUILD:-0}" != 1 ]; then
    zig build -Doptimize=ReleaseFast >/dev/null
fi
# shellcheck disable=SC1090
set +u
source "$ROS_SETUP"
set -u

fail() {
    echo "$1: FAIL"
    exit 1
}

# ddsz client -> rclpy server using the RMW named by $1.
client_case() {
    local rmw="$1" dialect="$2" domain="$3" label="$4"
    local server_log="/tmp/ddsz_ros2_service_${label}_server.log"
    ROS_DOMAIN_ID="$domain" RMW_IMPLEMENTATION="$rmw" python3 "$FIXTURE" add_two_ints >"$server_log" 2>&1 &
    local pid=$!
    sleep 3
    local out
    out=$(timeout 20 "$DDSZ" ros2-service-client "$domain" 10 add_two_ints 2 3 "$dialect" 2>&1 || true)
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    echo "$out" | grep -q "ros2-service sum=5" || {
        cat "$server_log"
        fail "$label ddsz client"
    }
    echo "$label ddsz client: PASS"
}

# ros2 CLI client (RMW named by $1) -> ddsz server.
server_case() {
    local rmw="$1" domain="$2" label="$3"
    local ddsz_log="/tmp/ddsz_ros2_service_${label}_ddsz.log"
    timeout 25 "$DDSZ" ros2-service-server "$domain" 20 add_two_ints >"$ddsz_log" 2>&1 &
    local pid=$!
    sleep 3
    local out
    out=$(ROS_DOMAIN_ID="$domain" RMW_IMPLEMENTATION="$rmw" timeout 15 \
        ros2 service call /add_two_ints example_interfaces/srv/AddTwoInts "{a: 6, b: 7}" 2>&1 || true)
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    echo "$out" | grep -q "sum=13" || {
        cat "$ddsz_log"
        fail "$label ddsz server"
    }
    echo "$label ddsz server: PASS"
}

client_case rmw_fastrtps_cpp fastdds "$DOMAIN" fastdds
client_case rmw_cyclonedds_cpp cyclone "$((DOMAIN + 1))" cyclone
server_case rmw_fastrtps_cpp "$((DOMAIN + 2))" fastdds
server_case rmw_cyclonedds_cpp "$((DOMAIN + 3))" cyclone

echo "ROS 2 service interop: PASS"
