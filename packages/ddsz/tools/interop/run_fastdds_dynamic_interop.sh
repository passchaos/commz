#!/usr/bin/env bash
# Verify the type-name fallback against a FastDDS dynamic type.
#
# DynamicPubSubType advertises TypeInformation using FastDDS's XTypes 1.2
# TypeObject layout, which differs from the CycloneDDS 0.10.5/XTypes 1.3
# layout ddsz emits. Both endpoints use the type name "DynSample", so the
# default TypeConsistency policy falls back to name matching. Two ddsz
# readers are exercised: a comptime reader and a runtime DynamicData reader.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_dynamic.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_dynamic

echo "== ddsz subscribers <- FastDDS dynamic publisher =="
/tmp/fastdds_dynamic "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_dynamic_pub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool subscribe-dynamic "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_dynamic_sub.log 2>&1 &
STATIC_PID=$!
./zig-out/bin/ddsz-tool subscribe-dynamic-runtime "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_dynamic_runtime_sub.log 2>&1 &
RUNTIME_PID=$!
wait $STATIC_PID || true
wait $RUNTIME_PID || true
wait $FASTDDS_PID || true

tail -2 /tmp/ddsz_dynamic_sub.log
tail -2 /tmp/ddsz_dynamic_runtime_sub.log
grep "FASTDDS_DYN_PUB" /tmp/fastdds_dynamic_pub.log || true

if ! grep -q "dynamic received=[1-9]" /tmp/ddsz_dynamic_sub.log; then
    echo "ddsz dynamic subscriber interop: FAIL"
    exit 1
fi
if ! grep -q "dynamic-runtime received=[1-9]" /tmp/ddsz_dynamic_runtime_sub.log; then
    echo "ddsz runtime DynamicData subscriber interop: FAIL"
    exit 1
fi
echo "ddsz dynamic subscriber interop: PASS (comptime and runtime readers)"

echo "== FastDDS dynamic subscriber <- ddsz runtime DynamicData publisher =="
/tmp/fastdds_dynamic "$SECONDS_TO_RUN" "$DOMAIN" sub >/tmp/fastdds_dynamic_sub.log 2>&1 &
FASTDDS_SUB_PID=$!
sleep 2
./zig-out/bin/ddsz-tool publish-dynamic-runtime "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_dynamic_pub.log 2>&1 || true
wait $FASTDDS_SUB_PID || true
tail -2 /tmp/fastdds_dynamic_sub.log
tail -2 /tmp/ddsz_dynamic_pub.log
if ! grep -q "FASTDDS_DYN_SUB received=[1-9]" /tmp/fastdds_dynamic_sub.log; then
    echo "FastDDS dynamic subscriber interop: FAIL"
    exit 1
fi
echo "FastDDS dynamic subscriber interop: PASS"
