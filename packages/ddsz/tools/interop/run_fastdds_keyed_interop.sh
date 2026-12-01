#!/usr/bin/env bash
# Verify keyed-topic interoperability with eProsima FastDDS: instance
# handles (RTPS KeyHash), dispose and unregister control samples in both
# directions.
#
# ddsz and FastDDS compute the same 16-byte KeyHash for the uint32 key
# (big-endian CDR padded to 16 bytes), so a dispose sent by one side must
# address the instance created by the other. FastDDS forces UDPv4 transport
# here because its default shared-memory path hides the control samples
# from this harness.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}
HANDLE1=00000001000000000000000000000000
HANDLE2=00000002000000000000000000000000

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_interop

# The publisher runs for SECONDS_TO_RUN/2 after the two-second discovery
# pause and then sends dispose/unregister, so its control samples can arrive
# just after the subscriber's nominal window. Keep the subscriber alive for
# two extra seconds instead of racing the publisher's acknowledgment drain.
echo "== FastDDS keyed subscriber <- ddsz keyed publisher =="
FASTDDS_UDP_ONLY=1 FASTDDS_RELIABLE=1 /tmp/fastdds_interop keyed-sub "$((SECONDS_TO_RUN + 2))" "$DOMAIN" \
    >/tmp/fastdds_keyed_sub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
DDSZ_RELIABLE=1 ./zig-out/bin/ddsz-tool publish-keyed-sample "$DOMAIN" "$((SECONDS_TO_RUN / 2))" \
    >/tmp/ddsz_keyed_pub.log 2>&1 || true
wait $FASTDDS_PID || true
grep "KEYED_PUB" /tmp/ddsz_keyed_pub.log || true
grep "FASTDDS_KEYED_SUB" /tmp/fastdds_keyed_sub.log || true
grep -E "FASTDDS_KEYED id=.*state=[24]" /tmp/fastdds_keyed_sub.log | tail -4 || true
if ! grep -q "FASTDDS_KEYED_SUB received=[1-9]" /tmp/fastdds_keyed_sub.log; then
    echo "ddsz keyed publisher -> FastDDS keyed subscriber: FAIL"
    exit 1
fi
if ! grep -q "KEYED_HANDLE id=1 handle=$HANDLE1" /tmp/ddsz_keyed_pub.log; then
    echo "ddsz keyed publisher -> FastDDS keyed subscriber: FAIL (unexpected KeyHash)"
    exit 1
fi
if ! grep -q "state=2 handle=$HANDLE1" /tmp/fastdds_keyed_sub.log ||
   ! grep -q "state=2 handle=$HANDLE2" /tmp/fastdds_keyed_sub.log; then
    echo "ddsz keyed publisher -> FastDDS keyed subscriber: FAIL (dispose not delivered)"
    exit 1
fi
echo "ddsz keyed publisher -> FastDDS keyed subscriber: PASS"

echo "== ddsz keyed subscriber <- FastDDS keyed publisher =="
DDSZ_RELIABLE=1 ./zig-out/bin/ddsz-tool subscribe-keyed-sample "$DOMAIN" "$((SECONDS_TO_RUN + 2))" \
    >/tmp/ddsz_keyed_sub.log 2>&1 &
DDSZ_PID=$!
sleep 2
FASTDDS_UDP_ONLY=1 FASTDDS_RELIABLE=1 /tmp/fastdds_interop keyed-pub "$((SECONDS_TO_RUN / 2))" "$DOMAIN" \
    >/tmp/fastdds_keyed_pub.log 2>&1 || true
wait $DDSZ_PID || true
grep "FASTDDS_KEYED_RC" /tmp/fastdds_keyed_pub.log || true
grep "KEYED_SUB" /tmp/ddsz_keyed_sub.log || true
grep "state=disposed" /tmp/ddsz_keyed_sub.log | tail -4 || true
if ! grep -q "KEYED_SUB received=[1-9]" /tmp/ddsz_keyed_sub.log; then
    echo "FastDDS keyed publisher -> ddsz keyed subscriber: FAIL"
    exit 1
fi
if ! grep -q "handle_mismatch=0" /tmp/ddsz_keyed_sub.log; then
    echo "FastDDS keyed publisher -> ddsz keyed subscriber: FAIL (KeyHash mismatch)"
    exit 1
fi
if ! grep -q "state=disposed handle=$HANDLE1" /tmp/ddsz_keyed_sub.log ||
   ! grep -q "state=disposed handle=$HANDLE2" /tmp/ddsz_keyed_sub.log; then
    echo "FastDDS keyed publisher -> ddsz keyed subscriber: FAIL (dispose/unregister not delivered)"
    exit 1
fi
echo "FastDDS keyed publisher -> ddsz keyed subscriber: PASS"
