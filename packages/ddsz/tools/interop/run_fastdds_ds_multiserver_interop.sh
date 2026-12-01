#!/usr/bin/env bash
# Verify FastDDS multi-server Discovery Server redundancy against two ddsz
# servers. Clients list both servers with the ROS_DISCOVERY_SERVER syntax; the
# list position defines each server's GUID prefix (44.53.<id>.5f...).
#
#   server 0: ddsz-tool discovery-server, DDSZ_DS_ID=0, port 11841
#   server 1: ddsz-tool discovery-server, DDSZ_DS_ID=1, port 11842
#
# Direction A uses both servers. Direction B stops server 0 first, so only
# server 1 can relay discovery; this checks per-server prefixes and failover.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
PORT0=${DDSZ_DS_PORT0:-11841}
PORT1=${DDSZ_DS_PORT1:-11842}
SERVERS="127.0.0.1:$PORT0;127.0.0.1:$PORT1"

if [ "${DDSZ_SKIP_BUILD:-0}" != 1 ]; then
    zig build >/dev/null
fi
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_interop

DDSZ_DS_PORT=$PORT0 DDSZ_DS_ID=0 DDSZ_PARTICIPANT_ID=0 \
    ./zig-out/bin/ddsz-tool discovery-server "$DOMAIN" $((SECONDS_TO_RUN * 4)) \
    >/tmp/ddsz_dsms_server0.log 2>&1 &
SERVER0=$!
DDSZ_DS_PORT=$PORT1 DDSZ_DS_ID=1 DDSZ_PARTICIPANT_ID=1 \
    ./zig-out/bin/ddsz-tool discovery-server "$DOMAIN" $((SECONDS_TO_RUN * 4)) \
    >/tmp/ddsz_dsms_server1.log 2>&1 &
SERVER1=$!
trap 'kill $SERVER0 $SERVER1 2>/dev/null || true' EXIT
sleep 2

echo "== FastDDS subscriber <- ddsz publisher through two discovery servers"
FASTDDS_UDP_ONLY=1 FASTDDS_RELIABLE=1 FASTDDS_DISCOVERY_SERVER="$SERVERS" \
    /tmp/fastdds_interop sub $((SECONDS_TO_RUN + 2)) "$DOMAIN" \
    >/tmp/fastdds_dsms_sub.log 2>&1 &
SUB_PID=$!
sleep 2
DDSZ_DISCOVERY_SERVER="$SERVERS" DDSZ_RELIABLE=1 \
    ./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" $((SECONDS_TO_RUN - 2)) \
    >/tmp/ddsz_dsms_pub.log 2>&1 || true
wait $SUB_PID || true
grep "FASTDDS_SUB" /tmp/fastdds_dsms_sub.log || true
if ! grep -q "FASTDDS_SUB received=[1-9]" /tmp/fastdds_dsms_sub.log; then
    echo "ddsz publisher -> FastDDS subscriber through two servers: FAIL"
    exit 1
fi
echo "ddsz publisher -> FastDDS subscriber through two servers: PASS"

echo "== stop server 0; FastDDS publisher -> ddsz subscriber through server 1"
kill $SERVER0 2>/dev/null || true
wait $SERVER0 2>/dev/null || true
sleep 1
DDSZ_DISCOVERY_SERVER="$SERVERS" DDSZ_RELIABLE=1 \
    ./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" $((SECONDS_TO_RUN + 2)) \
    >/tmp/ddsz_dsms_sub2.log 2>&1 &
SUB_PID=$!
sleep 2
FASTDDS_UDP_ONLY=1 FASTDDS_RELIABLE=1 FASTDDS_DISCOVERY_SERVER="$SERVERS" \
    /tmp/fastdds_interop pub $((SECONDS_TO_RUN - 2)) "$DOMAIN" \
    >/tmp/fastdds_dsms_pub2.log 2>&1 || true
wait $SUB_PID || true
grep "received=" /tmp/ddsz_dsms_sub2.log | tail -1 || true
if ! grep -q "received=[1-9]" /tmp/ddsz_dsms_sub2.log; then
    echo "FastDDS publisher -> ddsz subscriber with server 0 down: FAIL"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/ddsz_dsms_sub2.log; then
    echo "FastDDS publisher -> ddsz subscriber with server 0 down: FAIL (payload mismatch)"
    exit 1
fi
echo "FastDDS publisher -> ddsz subscriber with server 0 down: PASS"

# Optional third phase: run FastDDS's own discovery servers and check that the
# ddsz client derives the same per-server prefixes.
FASTDDS_SERVER_BIN="$FASTDDS_PREFIX/bin/fast-discovery-server"
if [ -x "$FASTDDS_SERVER_BIN" ]; then
    echo "== FastDDS discovery servers: ddsz publisher -> FastDDS subscriber"
    "$FASTDDS_SERVER_BIN" -i 0 -l 127.0.0.1 -p 11851 \
        >/tmp/fastdds_dsms_server0.log 2>&1 &
    FS0=$!
    "$FASTDDS_SERVER_BIN" -i 1 -l 127.0.0.1 -p 11852 \
        >/tmp/fastdds_dsms_server1.log 2>&1 &
    FS1=$!
    trap 'kill $SERVER0 $SERVER1 $FS0 $FS1 2>/dev/null || true' EXIT
    sleep 2
    FSERVERS="127.0.0.1:11851;127.0.0.1:11852"
    FASTDDS_UDP_ONLY=1 FASTDDS_RELIABLE=1 FASTDDS_DISCOVERY_SERVER="$FSERVERS" \
        /tmp/fastdds_interop sub $((SECONDS_TO_RUN + 2)) "$DOMAIN" \
        >/tmp/fastdds_dsms_sub3.log 2>&1 &
    SUB_PID=$!
    sleep 2
    DDSZ_DISCOVERY_SERVER="$FSERVERS" DDSZ_RELIABLE=1 \
        ./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" $((SECONDS_TO_RUN - 2)) \
        >/tmp/ddsz_dsms_pub3.log 2>&1 || true
    wait $SUB_PID || true
    grep "FASTDDS_SUB" /tmp/fastdds_dsms_sub3.log || true
    if ! grep -q "FASTDDS_SUB received=[1-9]" /tmp/fastdds_dsms_sub3.log; then
        echo "ddsz publisher -> FastDDS subscriber through FastDDS servers: FAIL"
        exit 1
    fi
    echo "ddsz publisher -> FastDDS subscriber through FastDDS servers: PASS"
else
    echo "fast-discovery-server not found; skipping the FastDDS-server phase"
fi
