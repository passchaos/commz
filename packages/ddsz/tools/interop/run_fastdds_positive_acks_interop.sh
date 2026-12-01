#!/usr/bin/env bash
# Verify the RTPS 2.4 DisablePositiveACKsQosPolicy against FastDDS 2.6.11.
# FastDDS advertises the policy on its reader; ddsz must parse it from SEDP
# and keep delivering reliable data without waiting for positive ACKs.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_interop

echo "== ddsz writer <- FastDDS reader with disable_positive_acks =="
FASTDDS_RELIABLE=1 FASTDDS_DISABLE_POSITIVE_ACKS=1 \
    /tmp/fastdds_interop sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_pa_sub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
DDSZ_RELIABLE=1 DDSZ_DISABLE_POSITIVE_ACKS=1 DDSZ_PRINT_ENDPOINTS=1 \
    ./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_pa_pub.log 2>&1 || true
wait $FASTDDS_PID || true
cat /tmp/ddsz_pa_pub.log
if ! grep -q "disable_positive_acks=true" /tmp/ddsz_pa_pub.log; then
    echo "ddsz did not parse FastDDS disable_positive_acks: FAIL"
    exit 1
fi
if ! grep -q "FASTDDS_SUB received=[1-9]" /tmp/fastdds_pa_sub.log; then
    echo "FastDDS reader did not receive ddsz samples: FAIL"
    exit 1
fi
echo "ddsz writer with FastDDS disable_positive_acks reader: PASS"

echo "== FastDDS writer -> ddsz reader with disable_positive_acks =="
FASTDDS_RELIABLE=1 FASTDDS_DISABLE_POSITIVE_ACKS=1 \
    /tmp/fastdds_interop pub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_pa_pub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
DDSZ_RELIABLE=1 DDSZ_DISABLE_POSITIVE_ACKS=1 \
    ./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_pa_sub.log 2>&1 || true
wait $FASTDDS_PID || true
cat /tmp/ddsz_pa_sub.log
if ! grep -q "received=[1-9]" /tmp/ddsz_pa_sub.log; then
    echo "ddsz reader with disable_positive_acks did not receive samples: FAIL"
    exit 1
fi
echo "ddsz reader with disable_positive_acks: PASS"
