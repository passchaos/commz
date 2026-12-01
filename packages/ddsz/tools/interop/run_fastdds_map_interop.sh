#!/usr/bin/env bash
# Verify XTypes map data interoperability with eProsima FastDDS.
#
# Both sides use the same manual TopicDataType wire layout: unsigned long id,
# then map<string, unsigned long> (entry count followed by key/value pairs).
# Each direction verifies the key strings, values and entry count.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_map.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_map

echo "== FastDDS map subscriber <- ddsz map publisher =="
/tmp/fastdds_map sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_map_sub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool publish-map "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_map_pub.log 2>&1 || true
wait $FASTDDS_PID || true
grep "FASTDDS_MAP_SUB" /tmp/fastdds_map_sub.log || true
if ! grep -q "FASTDDS_MAP_SUB received=[1-9]" /tmp/fastdds_map_sub.log; then
    echo "FastDDS map subscriber interop: FAIL"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/fastdds_map_sub.log; then
    echo "FastDDS map subscriber interop: FAIL (payload mismatch)"
    exit 1
fi
echo "FastDDS map subscriber interop: PASS"

echo "== ddsz map subscriber <- FastDDS map publisher =="
/tmp/fastdds_map pub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_map_pub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool subscribe-map "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_map_sub.log 2>&1 || true
wait $FASTDDS_PID || true
tail -2 /tmp/ddsz_map_sub.log
if ! grep -q "map received=[1-9]" /tmp/ddsz_map_sub.log; then
    echo "ddsz map subscriber interop: FAIL"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/ddsz_map_sub.log; then
    echo "ddsz map subscriber interop: FAIL (payload mismatch)"
    exit 1
fi
# The FastDDS publisher exits before the ddsz subscriber summary, so the
# final matched_writers count can already be zero; delivered samples and the
# payload check are the authoritative assertions.
echo "ddsz map subscriber interop: PASS"
