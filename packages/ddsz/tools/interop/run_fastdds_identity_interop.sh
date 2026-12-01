#!/usr/bin/env bash
# Verify DDS-RPC related sample identity (PID_RELATED_SAMPLE_IDENTITY)
# interoperability with eProsima FastDDS over UDP, in both directions.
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

echo "== FastDDS reader <- ddsz writer (related sample identity) =="
/tmp/fastdds_interop identity-sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_identity_sub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool publish-identity "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_identity_pub.log 2>&1 || true
wait $FASTDDS_PID || true
cat /tmp/fastdds_identity_sub.log
if ! grep -q "FASTDDS_IDENTITY_SUB .*related_sn=42 related_known=1" /tmp/fastdds_identity_sub.log; then
    echo "ddsz -> FastDDS related identity: FAIL"
    exit 1
fi
echo "ddsz -> FastDDS related identity: PASS"

echo "== ddsz reader <- FastDDS writer (related sample identity) =="
/tmp/fastdds_interop identity-pub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_identity_pub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool subscribe-identity "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_identity_sub.log 2>&1 || true
wait $FASTDDS_PID || true
cat /tmp/ddsz_identity_sub.log
if ! grep -q "identity received=[1-9].*related=[1-9].*last_related_sn=77" /tmp/ddsz_identity_sub.log; then
    echo "FastDDS -> ddsz related identity: FAIL"
    exit 1
fi
echo "FastDDS -> ddsz related identity: PASS"
