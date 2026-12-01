#!/usr/bin/env bash
# Verify DDS PropertyQosPolicy (PID_PROPERTY_LIST) parsing against FastDDS
# 2.6.11. FastDDS 2.6 propagates its built-in participant property
# `PARTICIPANT_TYPE=SIMPLE` but drops arbitrary application properties from
# SPDP; ddsz prints the discovered participant properties through
# DDSZ_PRINT_ENDPOINTS. Application property round-trips are covered by the
# ddsz-to-ddsz integration test.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_property_interop

echo "== ddsz parses FastDDS participant properties =="
    /tmp/fastdds_property_interop sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_prop_sub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
DDSZ_PRINT_ENDPOINTS=1 \
    ./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_prop_pub.log 2>&1 || true
wait $FASTDDS_PID || true
grep "participant property" /tmp/ddsz_prop_pub.log || true
if ! grep -q "participant property PARTICIPANT_TYPE=SIMPLE" /tmp/ddsz_prop_pub.log; then
    echo "ddsz did not parse FastDDS participant properties: FAIL"
    exit 1
fi
if ! grep -q "FASTDDS_SUB received=[1-9]" /tmp/fastdds_prop_sub.log; then
    echo "FastDDS subscriber did not receive samples: FAIL"
    exit 1
fi
echo "FastDDS participant property interop: PASS"
