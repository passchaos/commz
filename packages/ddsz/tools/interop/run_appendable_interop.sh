#!/usr/bin/env bash
# Verify @appendable XTypes TypeObjects and XCDR2 delimiter headers against
# CycloneDDS in both directions.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
FIXTURES=tools/interop/cyclone_appendable

zig build >/dev/null

$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/appendable_pub.c" "$FIXTURES/AppendableSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_appendable_pub
$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/appendable_sub.c" "$FIXTURES/AppendableSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_appendable_sub

echo "== ddsz appendable subscriber <- CycloneDDS appendable publisher (XCDR2) =="
/tmp/cyclone_appendable_pub ddsz/appendable "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_appendable_pub_a.log 2>&1 &
PUB_PID=$!
sleep 1
./zig-out/bin/ddsz-tool subscribe-appendable "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_appendable_sub.log 2>&1 || true
wait $PUB_PID || true
cat /tmp/ddsz_appendable_sub.log
if ! grep -q "received=[1-9].*wrong=0" /tmp/ddsz_appendable_sub.log; then
    echo "ddsz appendable subscriber interop: FAIL"
    exit 1
fi
echo "ddsz appendable subscriber interop: PASS"

echo "== CycloneDDS appendable subscriber <- ddsz appendable publisher (XCDR2) =="
./zig-out/bin/ddsz-tool publish-appendable "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_appendable_pub.log 2>&1 &
PUB_PID=$!
sleep 1
/tmp/cyclone_appendable_sub ddsz/appendable "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_appendable_sub.log 2>&1 || true
wait $PUB_PID || true
cat /tmp/cyclone_appendable_sub.log
if ! grep -q "APPENDABLE_SUB received=[1-9].*wrong=0.*matched=1" /tmp/cyclone_appendable_sub.log; then
    echo "CycloneDDS appendable subscriber interop: FAIL"
    exit 1
fi
echo "CycloneDDS appendable subscriber interop: PASS"
