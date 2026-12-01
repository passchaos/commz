#!/usr/bin/env bash
# Verify ddsz parses a FastDDS dynamic-type content-filtered reader's SEDP
# property, and that FastDDS receives only matching ddsz samples.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_filter_reader.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_filter_reader

# Keep the FastDDS reader alive a little longer than the ddsz publisher so
# the endpoint view is printed while the remote reader still exists.
/tmp/fastdds_filter_reader "$((SECONDS_TO_RUN + 2))" "$DOMAIN" >/tmp/fastdds_dyn_filter_sub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
DDSZ_PRINT_ENDPOINTS=1 ./zig-out/bin/ddsz-tool publish-dynamic \
    "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_dyn_filter_pub.log 2>&1 || true
wait $FASTDDS_PID || true

cat /tmp/fastdds_dyn_filter_sub.log
echo "--- ddsz endpoint view ---"
cat /tmp/ddsz_dyn_filter_pub.log

if ! grep -q 'filter class=DDSSQL related="ddsz/dyn" expr="seq > 100"' /tmp/ddsz_dyn_filter_pub.log; then
    echo "FastDDS filter reader interop: FAIL (content filter property not parsed)"
    exit 1
fi
if ! grep -q "FASTDDS_DYN_FILTER_SUB received=[1-9]" /tmp/fastdds_dyn_filter_sub.log; then
    echo "FastDDS filter reader interop: FAIL (no samples received)"
    exit 1
fi
min_seq=$(sed -n 's/.*min_seq=\([0-9]*\).*/\1/p' /tmp/fastdds_dyn_filter_sub.log | tail -1)
if [ -z "$min_seq" ] || [ "$min_seq" -le 100 ]; then
    echo "FastDDS filter reader interop: FAIL (min_seq=${min_seq:-unknown} <= 100)"
    exit 1
fi
echo "FastDDS filter reader interop: PASS (min_seq=$min_seq)"
