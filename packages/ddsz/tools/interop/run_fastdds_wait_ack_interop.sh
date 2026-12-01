#!/usr/bin/env bash
# Verify that a FastDDS reliable writer's wait_for_acknowledgments is served
# promptly by a ddsz reader: the reader flushes its rate-limited positive ACK
# from its own event loop, without a ddsz writer heartbeat.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
ROUNDS=${2:-200}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_interop

echo "== FastDDS writer wait_for_acknowledgments <- ddsz reader =="
DDSZ_RELIABLE=1 ./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" 30 >/tmp/ddsz_wait_ack_sub.log 2>&1 &
SUB_PID=$!
sleep 2
FASTDDS_RELIABLE=1 /tmp/fastdds_interop wait-ack-pub "$ROUNDS" "$DOMAIN" >/tmp/fastdds_wait_ack_pub.log 2>&1
kill "$SUB_PID" 2>/dev/null || true
wait "$SUB_PID" 2>/dev/null || true
cat /tmp/fastdds_wait_ack_pub.log
if ! grep -q "FASTDDS_WAIT_ACK" /tmp/fastdds_wait_ack_pub.log; then
    echo "FastDDS wait_for_acknowledgments against ddsz reader: FAIL"
    exit 1
fi
P50=$(sed -n 's/.*p50=\([0-9]*\)us.*/\1/p' /tmp/fastdds_wait_ack_pub.log)
if [ -z "$P50" ] || [ "$P50" -ge 50000 ]; then
    echo "FastDDS wait_for_acknowledgments p50 ${P50:-unknown}us exceeds 50 ms: FAIL"
    exit 1
fi
echo "FastDDS wait_for_acknowledgments against ddsz reader: PASS (p50 ${P50}us)"
