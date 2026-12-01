#!/usr/bin/env bash
# Verify FastDDS-compatible QoS XML profile parsing.
#
# FastDDS loads tools/interop/qos_profiles.xml and prints the writer QoS it
# parsed; ddsz-tool loads the same document through dds.qos_profiles. The
# normalized lines must match for the policies FastDDS 2.6 supports.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
XML=tools/interop/qos_profiles.xml
PROFILE=${1:-test_writer}

zig build >/dev/null

$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_qos_profile_oracle.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_qos_oracle

if ! /tmp/fastdds_qos_oracle "$XML" "$PROFILE" >/tmp/fastdds_qos_profile.raw 2>/tmp/fastdds_qos_oracle.err; then
    echo "FastDDS QoS oracle failed:"
    cat /tmp/fastdds_qos_oracle.err
    exit 1
fi
grep '^writer ' /tmp/fastdds_qos_profile.raw >/tmp/fastdds_qos_profile.out
DDSZ_QOS_PROFILE_XML="$(cat "$XML")" ./zig-out/bin/ddsz-tool qos-profile "$PROFILE" 2>&1 | grep '^writer ' >/tmp/ddsz_qos_profile.out

echo "FastDDS: $(cat /tmp/fastdds_qos_profile.out)"
echo "ddsz:    $(cat /tmp/ddsz_qos_profile.out)"
if ! diff -u /tmp/fastdds_qos_profile.out /tmp/ddsz_qos_profile.out; then
    echo "QoS profile interop: FAIL"
    exit 1
fi
echo "QoS profile interop: PASS"
