#!/usr/bin/env bash
# Verify TypeConsistencyEnforcement against Eclipse CycloneDDS 0.10.5.
#
# CycloneDDS 0.10.5 ignores string bounds by default (the DDS default
# TypeConsistencyEnforcement policy), so an unbounded ddsz writer matches a
# bounded Cyclone reader. DISALLOW_TYPE_COERCION requires the exact minimal
# type id; a structurally different ddsz reader must not match, while an
# identical structure (different type name) must.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
FIXTURES=tools/interop/cyclone_bounded

zig build >/dev/null

for f in bounded_pub bounded_sub unbounded_pub unbounded_sub; do
    $CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
        "$FIXTURES/$f.c" "$FIXTURES/BoundedSample.c" "$FIXTURES/UnboundedSample.c" \
        -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
        -o "/tmp/cyclone_$f"
done

echo "== CycloneDDS bounded reader <- ddsz unbounded writer (default policy) =="
/tmp/cyclone_bounded_sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_bounded_sub.log 2>&1 &
CY_PID=$!
sleep 2
./zig-out/bin/ddsz-tool publish-bounded-flat "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_bounded_pub.log 2>&1 || true
wait $CY_PID || true
grep "BOUNDED_SUB" /tmp/cyclone_bounded_sub.log || true
if ! grep -q "BOUNDED_SUB received=[1-9]" /tmp/cyclone_bounded_sub.log; then
    echo "bounded default-policy interop: FAIL"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/cyclone_bounded_sub.log; then
    echo "bounded default-policy interop: FAIL (payload mismatch)"
    exit 1
fi
echo "bounded default-policy interop: PASS"

echo "== ddsz DISALLOW reader with a different structure <- CycloneDDS writer =="
DDSZ_TYPE_CONSISTENCY=disallow ./zig-out/bin/ddsz-tool subscribe-bounded-diff "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_bounded_diff.log 2>&1 &
DDSZ_PID=$!
sleep 2
/tmp/cyclone_unbounded_pub "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_unbounded_pub.log 2>&1 || true
wait $DDSZ_PID || true
tail -1 /tmp/ddsz_bounded_diff.log
if ! grep -q "received=0" /tmp/ddsz_bounded_diff.log; then
    echo "DISALLOW different-structure interop: FAIL (unexpected samples)"
    exit 1
fi
if ! grep -q "matched_writers=0" /tmp/ddsz_bounded_diff.log; then
    echo "DISALLOW different-structure interop: FAIL (unexpected match)"
    exit 1
fi
echo "DISALLOW different-structure interop: PASS"

echo "== ddsz DISALLOW reader with the same structure <- CycloneDDS writer =="
DDSZ_TYPE_CONSISTENCY=disallow ./zig-out/bin/ddsz-tool subscribe-bounded-flat "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_bounded_flat.log 2>&1 &
DDSZ_PID=$!
sleep 2
/tmp/cyclone_unbounded_pub "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_unbounded_pub2.log 2>&1 || true
wait $DDSZ_PID || true
tail -1 /tmp/ddsz_bounded_flat.log
if ! grep -q "bounded-flat sub received=[1-9]" /tmp/ddsz_bounded_flat.log; then
    echo "DISALLOW same-structure interop: FAIL (no samples)"
    exit 1
fi
echo "DISALLOW same-structure interop: PASS"
