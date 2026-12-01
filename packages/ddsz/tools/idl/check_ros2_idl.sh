#!/usr/bin/env bash
# Compile every IDL file shipped by a ROS 2 installation with ddsz-idlc.
#
# ROS 2 message IDL uses @verbatim annotations, @default member values,
# predefined TRUE/FALSE constants and IDL keywords as member names; this
# script is the regression gate for that corpus.
#
#   tools/idl/check_ros2_idl.sh [ros_prefix]
#
# Defaults to /opt/ros/humble. Exits non-zero when any file fails.
set -euo pipefail
cd "$(dirname "$0")/../.."

ROS_PREFIX=${1:-${ROS_PREFIX:-/opt/ros/humble}}
OUT_DIR=${OUT_DIR:-/tmp/ddsz_ros2_idl}

zig build >/dev/null

if [ ! -d "$ROS_PREFIX/share" ]; then
    echo "ROS 2 share directory not found: $ROS_PREFIX/share" >&2
    exit 2
fi

mkdir -p "$OUT_DIR"
pass=0
fail=0
: >"$OUT_DIR/failures.txt"
while IFS= read -r file; do
    if ./zig-out/bin/ddsz-idlc -I "$ROS_PREFIX/share" "$file" \
        -o "$OUT_DIR/generated.zig" >"$OUT_DIR/last.log" 2>&1; then
        pass=$((pass + 1))
    else
        fail=$((fail + 1))
        {
            echo "== $file"
            head -3 "$OUT_DIR/last.log"
        } >>"$OUT_DIR/failures.txt"
    fi
done < <(find "$ROS_PREFIX/share" -name '*.idl' | sort)

echo "ROS 2 IDL corpus: $pass passed, $fail failed"
if [ "$fail" -ne 0 ]; then
    cat "$OUT_DIR/failures.txt"
    exit 1
fi
