#!/usr/bin/env bash
# Verify Discovery Server discovery over TCP, in both directions.
#
#   1. ddsz discovery server (TCP-only) <- FastDDS subscriber, ddsz publisher
#   2. fast-discovery-server (TCP)      <- ddsz subscriber, FastDDS publisher
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
SERVER_TCP=${DDSZ_DS_TCP_PORT:-42100}
SERVER_TCP2=${DDSZ_DS_TCP_PORT2:-42110}
SUB_TCP=${DDSZ_DS_TCP_SUB_PORT:-42101}
PUB_TCP=${DDSZ_DS_TCP_PUB_PORT:-42102}
# FastDDS treats the participant with the lower listening port as the TCP
# server and waits for the peer to connect. The ddsz subscriber must listen
# above the FastDDS publisher so its ACK traffic opens the connection that
# carries user data.
SUB_TCP2=${DDSZ_DS_TCP_SUB_PORT2:-42112}
PUB_TCP2=${DDSZ_DS_TCP_PUB_PORT2:-42111}
SERVER_UDP2=${DDSZ_DS_UDP_PORT2:-11871}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_interop_ds_tcp

echo "== FastDDS subscriber <- ddsz publisher (ddsz TCP discovery server) =="
DDSZ_TCP_PORT=$SERVER_TCP DDSZ_TCP_ONLY=1 DDSZ_TCP_DIALECT=fastdds \
    ./zig-out/bin/ddsz-tool discovery-server "$DOMAIN" $((SECONDS_TO_RUN * 2 + 10)) \
    >/tmp/ddsz_ds_tcp_server.log 2>&1 &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null || true' EXIT
sleep 1
cat /tmp/ddsz_ds_tcp_server.log
FASTDDS_TCP_DS=1 FASTDDS_TCP_PORT=$SUB_TCP FASTDDS_RELIABLE=1 \
    FASTDDS_DISCOVERY_SERVER="TCPv4:[127.0.0.1]:$SERVER_TCP" \
    /tmp/fastdds_interop_ds_tcp sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_ds_tcp_sub.log 2>&1 &
SUB_PID=$!
sleep 2
DDSZ_DISCOVERY_SERVER="TCPv4:[127.0.0.1]:$SERVER_TCP" DDSZ_TCP_PORT=$PUB_TCP \
    DDSZ_TCP_DIALECT=fastdds DDSZ_RELIABLE=1 \
    ./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$((SECONDS_TO_RUN - 2))" \
    >/tmp/ddsz_ds_tcp_pub.log 2>&1 || true
wait $SUB_PID || true
kill $SERVER_PID 2>/dev/null || true
wait $SERVER_PID 2>/dev/null || true
cat /tmp/fastdds_ds_tcp_sub.log
grep -q "FASTDDS_SUB received=[1-9]" /tmp/fastdds_ds_tcp_sub.log || {
    echo "ddsz publisher -> FastDDS subscriber via ddsz TCP discovery server: FAIL"
    exit 1
}
echo "ddsz publisher -> FastDDS subscriber via ddsz TCP discovery server: PASS"

echo "== ddsz subscriber <- FastDDS publisher (FastDDS TCP discovery server) =="
fast-discovery-server -i 0 -l 127.0.0.1 -p $SERVER_UDP2 -t 127.0.0.1 -q $SERVER_TCP2 \
    >/tmp/fastdds_ds_tcp_server.log 2>&1 &
SERVER2_PID=$!
trap 'kill $SERVER_PID $SERVER2_PID 2>/dev/null || true' EXIT
sleep 1
DDSZ_DISCOVERY_SERVER="TCPv4:[127.0.0.1]:$SERVER_TCP2" DDSZ_TCP_PORT=$SUB_TCP2 \
    DDSZ_TCP_DIALECT=fastdds DDSZ_RELIABLE=1 \
    ./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$SECONDS_TO_RUN" \
    >/tmp/ddsz_ds_tcp_sub2.log 2>&1 &
SUB2_PID=$!
sleep 2
FASTDDS_TCP_DS=1 FASTDDS_TCP_PORT=$PUB_TCP2 FASTDDS_RELIABLE=1 \
    FASTDDS_DISCOVERY_SERVER="TCPv4:[127.0.0.1]:$SERVER_TCP2" \
    /tmp/fastdds_interop_ds_tcp pub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_ds_tcp_pub2.log 2>&1 || true
wait $SUB2_PID || true
kill $SERVER2_PID 2>/dev/null || true
wait $SERVER2_PID 2>/dev/null || true
cat /tmp/ddsz_ds_tcp_sub2.log
grep -q "received=[1-9]" /tmp/ddsz_ds_tcp_sub2.log || {
    echo "FastDDS publisher -> ddsz subscriber via FastDDS TCP discovery server: FAIL"
    exit 1
}
echo "FastDDS publisher -> ddsz subscriber via FastDDS TCP discovery server: PASS"
