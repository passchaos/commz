#!/usr/bin/env bash
# Verify ddsz <-> FastDDS interoperability through a FastDDS Discovery Server.
#
# Both clients run in Discovery Server mode: SPDP is unicast to the server and
# the server relays participant and endpoint discovery. Data itself stays
# peer-to-peer, as in the FastDDS implementation.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
FDS=${FAST_DISCOVERY_SERVER:-$FASTDDS_PREFIX/bin/fast-discovery-server}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}
PORT=${DDSZ_DS_PORT:-11811}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_interop

"$FDS" -i 0 -l 127.0.0.1 -p "$PORT" >/tmp/fastdds_ds_server.log 2>&1 &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null || true' EXIT
sleep 1

echo "== FastDDS subscriber <- ddsz publisher (discovery server) =="
FASTDDS_DISCOVERY_SERVER=127.0.0.1:$PORT FASTDDS_RELIABLE=1 \
    /tmp/fastdds_interop sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_ds_sub.log 2>&1 &
SUB_PID=$!
sleep 2
DDSZ_DISCOVERY_SERVER=127.0.0.1:$PORT DDSZ_RELIABLE=1 \
    ./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$((SECONDS_TO_RUN - 2))" \
    >/tmp/ddsz_ds_pub.log 2>&1 || true
wait $SUB_PID || true
cat /tmp/fastdds_ds_sub.log
grep -q "FASTDDS_SUB received=[1-9]" /tmp/fastdds_ds_sub.log || {
    echo "ddsz publisher -> FastDDS subscriber via discovery server: FAIL"
    exit 1
}
echo "ddsz publisher -> FastDDS subscriber via discovery server: PASS"

echo "== ddsz subscriber <- FastDDS publisher (discovery server) =="
FASTDDS_DISCOVERY_SERVER=127.0.0.1:$PORT FASTDDS_RELIABLE=1 \
    /tmp/fastdds_interop pub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_ds_pub.log 2>&1 &
PUB_PID=$!
sleep 2
DDSZ_DISCOVERY_SERVER=127.0.0.1:$PORT DDSZ_RELIABLE=1 \
    ./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$((SECONDS_TO_RUN - 2))" \
    >/tmp/ddsz_ds_sub.log 2>&1 || true
wait $PUB_PID || true
cat /tmp/ddsz_ds_sub.log
grep -q "received=[1-9]" /tmp/ddsz_ds_sub.log || {
    echo "FastDDS publisher -> ddsz subscriber via discovery server: FAIL"
    exit 1
}
echo "FastDDS publisher -> ddsz subscriber via discovery server: PASS"
