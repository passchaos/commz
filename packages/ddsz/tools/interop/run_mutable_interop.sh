#!/usr/bin/env bash
# Verify @mutable XTypes TypeObjects and XCDR2 PL_CDR2/EMHEADER encoding
# against CycloneDDS in both directions.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
FIXTURES=tools/interop/cyclone_mutable

zig build >/dev/null

$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/mutable_pub.c" "$FIXTURES/MutableSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_mutable_pub
$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/mutable_sub.c" "$FIXTURES/MutableSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_mutable_sub

echo "== ddsz mutable subscriber <- CycloneDDS mutable publisher (XCDR2) =="
/tmp/cyclone_mutable_pub ddsz/mutable "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_mutable_pub_a.log 2>&1 &
PUB_PID=$!
sleep 1
./zig-out/bin/ddsz-tool subscribe-mutable "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_mutable_sub.log 2>&1 || true
wait $PUB_PID || true
cat /tmp/ddsz_mutable_sub.log
if ! grep -q "received=[1-9].*wrong=0.*matched=1" /tmp/ddsz_mutable_sub.log; then
    echo "ddsz mutable subscriber interop: FAIL"
    exit 1
fi
echo "ddsz mutable subscriber interop: PASS"

echo "== CycloneDDS mutable subscriber <- ddsz mutable publisher (XCDR2) =="
./zig-out/bin/ddsz-tool publish-mutable "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_mutable_pub.log 2>&1 &
PUB_PID=$!
sleep 1
/tmp/cyclone_mutable_sub ddsz/mutable "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_mutable_sub.log 2>&1 || true
wait $PUB_PID || true
cat /tmp/cyclone_mutable_sub.log
if ! grep -q "MUTABLE_SUB received=[1-9].*wrong=0" /tmp/cyclone_mutable_sub.log; then
    echo "CycloneDDS mutable subscriber interop: FAIL"
    exit 1
fi
echo "CycloneDDS mutable subscriber interop: PASS"
