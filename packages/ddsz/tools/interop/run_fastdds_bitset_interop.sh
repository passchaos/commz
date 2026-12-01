#!/usr/bin/env bash
# Verify XTypes bitset data interoperability with eProsima FastDDS.
#
# Both sides use the same manual TopicDataType wire layout (fastddsgen's
# bitset encoding) and the same type name, so discovery matches without
# TypeObject exchange. Each direction checks that every bitfield keeps its
# declared width and holder type on the wire.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_bitset.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_bitset

echo "== FastDDS bitset subscriber <- ddsz bitset publisher =="
/tmp/fastdds_bitset sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_bitset_sub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool publish-bitset "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_bitset_pub.log 2>&1 || true
wait $FASTDDS_PID || true
grep "FASTDDS_BITSET_SUB" /tmp/fastdds_bitset_sub.log || true
if ! grep -q "FASTDDS_BITSET_SUB received=[1-9]" /tmp/fastdds_bitset_sub.log; then
    echo "FastDDS bitset subscriber interop: FAIL"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/fastdds_bitset_sub.log; then
    echo "FastDDS bitset subscriber interop: FAIL (payload mismatch)"
    exit 1
fi
echo "FastDDS bitset subscriber interop: PASS"

echo "== ddsz bitset subscriber <- FastDDS bitset publisher =="
/tmp/fastdds_bitset pub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_bitset_pub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool subscribe-bitset "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_bitset_sub.log 2>&1 || true
wait $FASTDDS_PID || true
tail -2 /tmp/ddsz_bitset_sub.log
if ! grep -q "bitset received=[1-9]" /tmp/ddsz_bitset_sub.log; then
    echo "ddsz bitset subscriber interop: FAIL"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/ddsz_bitset_sub.log; then
    echo "ddsz bitset subscriber interop: FAIL (payload mismatch)"
    exit 1
fi
# The FastDDS publisher exits before the ddsz subscriber summary, so the
# final matched_writers count can already be zero; delivered samples and the
# payload check are the authoritative assertions.
echo "ddsz bitset subscriber interop: PASS"
