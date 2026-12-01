#!/usr/bin/env bash
# Verify SPDP/SEDP/data interoperability with eProsima FastDDS over UDP.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-5}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_interop

echo "== FastDDS subscriber <- ddsz publisher =="
/tmp/fastdds_interop sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_sub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_pub_sample.log 2>&1 || true
wait $FASTDDS_PID || true
cat /tmp/fastdds_sub.log
if ! grep -q "FASTDDS_SUB received=[1-9]" /tmp/fastdds_sub.log; then
    echo "FastDDS subscriber interop: FAIL"
    exit 1
fi
echo "FastDDS subscriber interop: PASS"

echo "== ddsz subscriber <- FastDDS publisher =="
/tmp/fastdds_interop pub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_pub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_sub_sample.log 2>&1 || true
wait $FASTDDS_PID || true
cat /tmp/ddsz_sub_sample.log
if ! grep -q "received=[1-9]" /tmp/ddsz_sub_sample.log; then
    echo "ddsz subscriber interop: FAIL"
    exit 1
fi
echo "ddsz subscriber interop: PASS"
