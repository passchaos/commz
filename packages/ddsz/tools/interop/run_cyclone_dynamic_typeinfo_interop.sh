#!/usr/bin/env bash
# Verify runtime DynamicData TypeInformation against CycloneDDS.
#
# The ddsz side builds the DdszSample type at runtime (seq/key/baggage) and
# advertises a TypeObject generated from that descriptor. The CycloneDDS side
# uses the idlc-generated DdszSample type. The ddsz reader enables
# DISALLOW_TYPE_COERCION, so a successful match requires the minimal TypeObject
# hashes to be identical.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONE_PREFIX=${CYCLONE_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}
FIXTURES=tools/interop/cyclone_sample

zig build >/dev/null
$CC -O2 -I"$CYCLONE_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/sample_pub.c" "$FIXTURES/DdszSample.c" \
    -L"$CYCLONE_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONE_PREFIX/lib" \
    -o /tmp/cyclone_dyn_pub
$CC -O2 -I"$CYCLONE_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/sample_sub.c" "$FIXTURES/DdszSample.c" \
    -L"$CYCLONE_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONE_PREFIX/lib" \
    -o /tmp/cyclone_dyn_sub

echo "== ddsz runtime DynamicData reader <- CycloneDDS publisher =="
/tmp/cyclone_dyn_pub ddsz/interop "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_dyn_pub.log 2>&1 &
PUB_PID=$!
sleep 2
./zig-out/bin/ddsz-tool subscribe-dynamic-cyclone "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_dyn_cy_sub.log 2>&1 || true
wait $PUB_PID || true
tail -2 /tmp/ddsz_dyn_cy_sub.log
grep "SAMPLE_PUB" /tmp/cyclone_dyn_pub.log || true
if ! grep -q "dynamic-cyclone received=[1-9]" /tmp/ddsz_dyn_cy_sub.log; then
    echo "CycloneDDS dynamic TypeInformation interop: FAIL (reader received no samples)"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/ddsz_dyn_cy_sub.log; then
    echo "CycloneDDS dynamic TypeInformation interop: FAIL (wrong payload)"
    exit 1
fi

echo "== CycloneDDS subscriber <- ddsz runtime DynamicData writer =="
/tmp/cyclone_dyn_sub ddsz/interop "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_dyn_sub.log 2>&1 &
SUB_PID=$!
sleep 2
./zig-out/bin/ddsz-tool publish-dynamic-cyclone "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_dyn_cy_pub.log 2>&1 || true
wait $SUB_PID || true
tail -2 /tmp/cyclone_dyn_sub.log
tail -2 /tmp/ddsz_dyn_cy_pub.log
if ! grep -q "SAMPLE_SUB received=[1-9]" /tmp/cyclone_dyn_sub.log; then
    echo "CycloneDDS dynamic TypeInformation interop: FAIL (Cyclone subscriber received no samples)"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/cyclone_dyn_sub.log; then
    echo "CycloneDDS dynamic TypeInformation interop: FAIL (Cyclone subscriber saw wrong payload)"
    exit 1
fi
echo "CycloneDDS dynamic TypeInformation interop: PASS (both directions)"
