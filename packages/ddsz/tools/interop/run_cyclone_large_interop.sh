#!/usr/bin/env bash
# Verify 100 KiB fragmented samples against Eclipse CycloneDDS 0.10.5.
#
# Both directions use reliable QoS. CycloneDDS fragments large samples over
# UDP; ddsz uses DATA_FRAG with the RTPS 2.5 flag layout (no data flag, bit 2
# is key-only).
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
FIXTURES=tools/interop/cyclone_large

if [ "${DDSZ_SKIP_BUILD:-0}" != 1 ]; then
    zig build >/dev/null
fi

$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/large_pub.c" "$FIXTURES/LargeSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_large_pub
$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/large_sub.c" "$FIXTURES/LargeSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_large_sub

echo "== CycloneDDS subscriber <- ddsz 100 KiB publisher =="
/tmp/cyclone_large_sub ddsz/large "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_large_sub.log 2>&1 &
CY_PID=$!
sleep 2
./zig-out/bin/ddsz-tool publish-large "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_large_pub.log 2>&1 || true
wait $CY_PID || true
grep "LARGE_SUB" /tmp/cyclone_large_sub.log || true
if ! grep -q "LARGE_SUB received=[1-9]" /tmp/cyclone_large_sub.log; then
    echo "CycloneDDS large subscriber interop: FAIL"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/cyclone_large_sub.log; then
    echo "CycloneDDS large subscriber interop: FAIL (payload mismatch)"
    exit 1
fi
echo "CycloneDDS large subscriber interop: PASS"

echo "== ddsz subscriber <- CycloneDDS 100 KiB publisher =="
/tmp/cyclone_large_pub ddsz/large "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_large_pub.log 2>&1 &
CY_PID=$!
sleep 2
./zig-out/bin/ddsz-tool subscribe-large "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_large_sub.log 2>&1 || true
wait $CY_PID || true
tail -1 /tmp/ddsz_large_sub.log
grep "LARGE_PUB" /tmp/cyclone_large_pub.log || true
if ! grep -q "large received=[1-9]" /tmp/ddsz_large_sub.log; then
    echo "ddsz large subscriber interop: FAIL"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/ddsz_large_sub.log; then
    echo "ddsz large subscriber interop: FAIL (payload mismatch)"
    exit 1
fi
echo "ddsz large subscriber interop: PASS"
