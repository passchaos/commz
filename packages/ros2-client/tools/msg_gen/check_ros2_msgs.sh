#!/usr/bin/env bash
# Parse and validate every ROS 2 .msg/.srv/.action under a ROS installation.
#
# Usage:
#   tools/msg_gen/check_ros2_msgs.sh            # parse + validate
#   tools/msg_gen/check_ros2_msgs.sh --compile  # also generate and compile
#
# Some ROS packages reference types defined in .idl files only; those
# references are reported as warnings because this tool intentionally handles
# .msg/.srv/.action sources.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
zig="${ZIG:-zig}"
ros_share="${ROS_SHARE:-/opt/ros/humble/share}"

if [[ ! -d "$ros_share" ]]; then
  echo "ROS share directory not found: $ros_share" >&2
  exit 1
fi

(cd "$root" && "$zig" build msg-gen)
cli="$root/zig-out/bin/ros2-msg-gen"
"$cli" check --interface-dir "$ros_share" --allow-unresolved

if [[ "${1:-}" != "--compile" ]]; then
  exit 0
fi

# Generate every standard package except the one whose .msg references an
# .idl-only type, then compile all generated Zig types.
pkgs="$("$cli" list --interface-dir "$ros_share" --allow-unresolved 2>&1 |
  awk -F/ 'NF >= 3 { print $1 }' |
  sort -u |
  grep -v '^warning:' |
  grep -v 'rosbag2_storage_mcap_testdata' |
  paste -sd, -)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
"$cli" generate --interface-dir "$ros_share" --packages "$pkgs" --out "$tmp/ros_msgs.zig"
cat > "$tmp/test.zig" <<'ZIG'
const std = @import("std");
const gen = @import("gen");
test {
    std.testing.refAllDecls(gen);
}
ZIG
(cd "$root/../ddsz" && "$zig" test \
  --dep gen -Mroot="$tmp/test.zig" \
  --dep ddsz -Mgen="$tmp/ros_msgs.zig" \
  --dep vail -Mddsz=src/ddsz.zig \
  -Mvail="$root/../../../vail/src/root.zig")
