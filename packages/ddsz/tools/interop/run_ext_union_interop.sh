#!/usr/bin/env bash
# Verify final and appendable unions (integer discriminator, default member,
# string case) against CycloneDDS 0.10.5 in both directions.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
FIXTURES=tools/interop/cyclone_ext_union

zig build >/dev/null

for f in ext_union_pub ext_union_sub; do
    $CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
        "$FIXTURES/$f.c" "$FIXTURES/ExtUnionSample.c" \
        -L"$CYCLONEDDS_PREFIX/lib" -lddsc -lm -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
        -o "/tmp/cyclone_$f"
done

echo "== CycloneDDS subscriber <- ddsz publisher =="
/tmp/cyclone_ext_union_sub ddsz/interop_ext_union "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_ext_union_sub.log 2>&1 &
SUB_PID=$!
sleep 1
./zig-out/bin/ddsz-tool publish-ext-union "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_ext_union_pub.log 2>&1 || true
wait $SUB_PID || true
cat /tmp/cyclone_ext_union_sub.log
if ! grep -q "EXT_UNION_SUB received=[1-9].*wrong=0" /tmp/cyclone_ext_union_sub.log; then
    echo "CycloneDDS ext union subscriber interop: FAIL"
    exit 1
fi
echo "CycloneDDS ext union subscriber interop: PASS"

echo "== ddsz subscriber <- CycloneDDS publisher =="
./zig-out/bin/ddsz-tool subscribe-ext-union "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_ext_union_sub.log 2>&1 &
DDSZ_PID=$!
sleep 1
/tmp/cyclone_ext_union_pub ddsz/interop_ext_union "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_ext_union_pub.log 2>&1 || true
wait $DDSZ_PID || true
cat /tmp/ddsz_ext_union_sub.log
if ! grep -q "ext-union sub received=[1-9].*wrong=0" /tmp/ddsz_ext_union_sub.log; then
    echo "ddsz ext union subscriber interop: FAIL"
    exit 1
fi
echo "ddsz ext union subscriber interop: PASS"
