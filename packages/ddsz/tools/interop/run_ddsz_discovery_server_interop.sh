#!/usr/bin/env bash
# Verify that the ddsz Discovery Server replaces fast-discovery-server for
# FastDDS clients, in both directions.
#
#   ddsz-tool discovery-server   <- server
#   fastdds_interop sub/pub      <- FastDDS 2.6 clients in DS client mode
#   ddsz-tool publish/subscribe  <- ddsz clients in DS client mode
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
PORT=${DDSZ_DS_PORT:-11811}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_interop

DDSZ_DS_PORT=$PORT ./zig-out/bin/ddsz-tool discovery-server "$DOMAIN" $((SECONDS_TO_RUN * 2 + 10)) \
    >/tmp/ddsz_ds_server.log 2>&1 &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null || true' EXIT
sleep 1
cat /tmp/ddsz_ds_server.log

echo "== FastDDS subscriber <- ddsz publisher (ddsz discovery server) =="
FASTDDS_DISCOVERY_SERVER=127.0.0.1:$PORT FASTDDS_RELIABLE=1 \
    /tmp/fastdds_interop sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_ds_ddsz_sub.log 2>&1 &
SUB_PID=$!
sleep 2
DDSZ_DISCOVERY_SERVER=127.0.0.1:$PORT DDSZ_RELIABLE=1 \
    ./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$((SECONDS_TO_RUN - 2))" \
    >/tmp/ddsz_ds_ddsz_pub.log 2>&1 || true
wait $SUB_PID || true
cat /tmp/fastdds_ds_ddsz_sub.log
grep -q "FASTDDS_SUB received=[1-9]" /tmp/fastdds_ds_ddsz_sub.log || {
    echo "ddsz publisher -> FastDDS subscriber via ddsz discovery server: FAIL"
    exit 1
}
echo "ddsz publisher -> FastDDS subscriber via ddsz discovery server: PASS"

echo "== ddsz subscriber <- FastDDS publisher (ddsz discovery server) =="
FASTDDS_DISCOVERY_SERVER=127.0.0.1:$PORT FASTDDS_RELIABLE=1 \
    /tmp/fastdds_interop pub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_ds_ddsz_pub2.log 2>&1 &
PUB_PID=$!
sleep 2
DDSZ_DISCOVERY_SERVER=127.0.0.1:$PORT DDSZ_RELIABLE=1 \
    ./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$((SECONDS_TO_RUN - 2))" \
    >/tmp/ddsz_ds_ddsz_sub2.log 2>&1 || true
wait $PUB_PID || true
cat /tmp/ddsz_ds_ddsz_sub2.log
grep -q "received=[1-9]" /tmp/ddsz_ds_ddsz_sub2.log || {
    echo "FastDDS publisher -> ddsz subscriber via ddsz discovery server: FAIL"
    exit 1
}
echo "FastDDS publisher -> ddsz subscriber via ddsz discovery server: PASS"
