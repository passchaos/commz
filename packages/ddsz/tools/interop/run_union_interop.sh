#!/usr/bin/env bash
# Verify XTypes union TypeObjects and union CDR encoding against CycloneDDS:
# both directions must match the endpoint type and exchange union samples.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
FIXTURES=tools/interop/cyclone_union

zig build >/dev/null

$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/union_pub.c" "$FIXTURES/UnionSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_union_pub
$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/union_sub.c" "$FIXTURES/UnionSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_union_sub

echo "== ddsz union subscriber <- CycloneDDS union publisher =="
/tmp/cyclone_union_pub ddsz/union "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_union_pub_a.log 2>&1 &
PUB_PID=$!
sleep 1
./zig-out/bin/ddsz-tool subscribe-union "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_union_sub.log 2>&1 || true
wait $PUB_PID || true
cat /tmp/ddsz_union_sub.log
if ! grep -q "received=[1-9].*matched=1" /tmp/ddsz_union_sub.log; then
    echo "ddsz union subscriber interop: FAIL"
    exit 1
fi
echo "ddsz union subscriber interop: PASS"

echo "== CycloneDDS union subscriber <- ddsz union publisher =="
./zig-out/bin/ddsz-tool publish-union "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_union_pub.log 2>&1 &
PUB_PID=$!
sleep 1
/tmp/cyclone_union_sub ddsz/union "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_union_sub.log 2>&1 || true
wait $PUB_PID || true
cat /tmp/cyclone_union_sub.log
if ! grep -q "UNION_SUB received=[1-9].*wrong=0" /tmp/cyclone_union_sub.log; then
    echo "CycloneDDS union subscriber interop: FAIL"
    exit 1
fi
echo "CycloneDDS union subscriber interop: PASS"
