#!/usr/bin/env bash
# Verify RTPS over TCP interoperability with eProsima FastDDS 2.6.11.
#
# FastDDS's LARGE_DATA profile uses UDP only to bootstrap SPDP; SEDP and user
# data run over its RTCP transport (14-byte TCP header, logical ports, bind
# and open-port control messages). ddsz selects that dialect with
# DDSZ_TCP_DIALECT=fastdds and advertises its TCP locators with the standard
# UDP port numbers as FastDDS logical ports.
#
# FastDDS's TCP transport treats the participant with the lower listening
# port as the server: it waits for the peer to connect instead of dialing.
# Keep the ddsz port above the FastDDS port so both sides open the connection
# they expect (and ddsz's own dial covers the reverse direction).
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
FASTDDS_TCP_PORT=${FASTDDS_TCP_PORT:-5100}
DDSZ_TCP_PORT=${DDSZ_TCP_PORT:-60000}
RELIABLE=${RELIABLE:-0}
LARGE=${LARGE:-0}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_tcp_interop

export FASTDDS_LARGE_DATA=1
export FASTDDS_NO_SHM=1
export FASTDDS_TCP_PORT
export DDSZ_TCP_DIALECT=fastdds
export DDSZ_TCP_PORT
if [ "$RELIABLE" = "1" ]; then
    export DDSZ_RELIABLE=1
    export FASTDDS_RELIABLE=1
fi

if [ "$LARGE" = "1" ]; then
    FASTDDS_SUB_MODE=large-sub
    FASTDDS_PUB_MODE=large-pub
    DDSZ_PUB_MODE=publish-large
    DDSZ_SUB_MODE=subscribe-large
else
    FASTDDS_SUB_MODE=sub
    FASTDDS_PUB_MODE=pub
    DDSZ_PUB_MODE=publish-sample
    DDSZ_SUB_MODE=subscribe-sample
fi

echo "== FastDDS TCP subscriber <- ddsz TCP publisher =="
/tmp/fastdds_tcp_interop "$FASTDDS_SUB_MODE" "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_tcp_sub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool "$DDSZ_PUB_MODE" "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_tcp_pub.log 2>&1 || true
wait $FASTDDS_PID || true
grep "FASTDDS_SUB" /tmp/fastdds_tcp_sub.log || true
if ! grep -q "FASTDDS_SUB received=[1-9]" /tmp/fastdds_tcp_sub.log; then
    echo "FastDDS TCP subscriber interop: FAIL"
    exit 1
fi
echo "FastDDS TCP subscriber interop: PASS"

echo "== ddsz TCP subscriber <- FastDDS TCP publisher =="
/tmp/fastdds_tcp_interop "$FASTDDS_PUB_MODE" "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_tcp_pub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool "$DDSZ_SUB_MODE" "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_tcp_sub.log 2>&1 || true
wait $FASTDDS_PID || true
tail -2 /tmp/ddsz_tcp_sub.log
if ! grep -q "received=[1-9]" /tmp/ddsz_tcp_sub.log; then
    echo "ddsz TCP subscriber interop: FAIL"
    exit 1
fi
# The FastDDS publisher process exits before the ddsz subscriber prints its
# summary, so the final matched_writers count can already be zero; the
# delivered samples and payload check are the authoritative assertions.
echo "ddsz TCP subscriber interop: PASS"
