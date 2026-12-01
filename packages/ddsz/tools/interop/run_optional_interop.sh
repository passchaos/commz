#!/usr/bin/env bash
# Verify @optional member TypeObjects and XCDR2 presence encoding against
# CycloneDDS in both directions.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
FIXTURES=tools/interop/cyclone_optional

zig build >/dev/null

$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/optional_pub.c" "$FIXTURES/OptionalSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_optional_pub
$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/optional_sub.c" "$FIXTURES/OptionalSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_optional_sub

echo "== ddsz optional subscriber <- CycloneDDS optional publisher (XCDR2) =="
/tmp/cyclone_optional_pub ddsz/optional "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_optional_pub_a.log 2>&1 &
PUB_PID=$!
sleep 1
./zig-out/bin/ddsz-tool subscribe-optional "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_optional_sub.log 2>&1 || true
wait $PUB_PID || true
cat /tmp/ddsz_optional_sub.log
if ! grep -q "received=[1-9].*wrong=0.*present=[1-9].*absent=[1-9].*matched=1" /tmp/ddsz_optional_sub.log; then
    echo "ddsz optional subscriber interop: FAIL"
    exit 1
fi
echo "ddsz optional subscriber interop: PASS"

echo "== CycloneDDS optional subscriber <- ddsz optional publisher (XCDR2) =="
./zig-out/bin/ddsz-tool publish-optional "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_optional_pub.log 2>&1 &
PUB_PID=$!
sleep 1
/tmp/cyclone_optional_sub ddsz/optional "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_optional_sub.log 2>&1 || true
wait $PUB_PID || true
cat /tmp/cyclone_optional_sub.log
if ! grep -q "OPTIONAL_SUB received=[1-9].*wrong=0.*present=[1-9].*absent=[1-9]" /tmp/cyclone_optional_sub.log; then
    echo "CycloneDDS optional subscriber interop: FAIL"
    exit 1
fi
echo "CycloneDDS optional subscriber interop: PASS"
