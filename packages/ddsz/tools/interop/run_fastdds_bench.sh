#!/usr/bin/env bash
# Compare ddsz and FastDDS on the same host and transport (UDPv4 loopback).
#
# FastDDS is forced onto UDPv4 because its default shared-memory transport is
# out of scope for ddsz. Both sides use the same topic and type names, so
# either implementation can be the peer:
#
#   latency:    ddsz-bench pong-sync / ping-sync        <-> fastdds_bench latency-pong / latency-ping
#   throughput: ddsz-bench sub / pub                    <-> fastdds_bench throughput-sub / throughput-pub
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-60}
SECONDS_TO_RUN=${2:-6}
SAMPLES=${3:-5000}

# Benchmarks must compare optimized builds; the default `zig build` is Debug.
if [ "${DDSZ_SKIP_BUILD:-0}" != 1 ]; then
    zig build -Doptimize=ReleaseFast >/dev/null
fi
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_bench.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_bench

latency_ddsz() {
    local d=$1 reliable=$2
    local pong=pong-sync ping=ping-sync
    if [ "$reliable" = 1 ]; then pong=pong-sync-reliable; ping=ping-sync-reliable; fi
    ./zig-out/bin/ddsz-bench "$pong" "$d" 30 >/dev/null 2>&1 &
    local pid=$!
    sleep 1
    ./zig-out/bin/ddsz-bench "$ping" "$d" "$SAMPLES" 2>&1 | grep "RESULT"
    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

latency_fastdds() {
    local d=$1 reliable=$2
    local env_prefix=()
    if [ "$reliable" = 1 ]; then env_prefix=(env FASTDDS_RELIABLE=1); fi
    FASTDDS_UDP_ONLY=1 "${env_prefix[@]}" /tmp/fastdds_bench latency-pong 30 "$d" >/dev/null 2>&1 &
    local pid=$!
    sleep 3
    FASTDDS_UDP_ONLY=1 "${env_prefix[@]}" /tmp/fastdds_bench latency-ping "$SAMPLES" "$d" 2>&1 | grep "FASTDDS_BENCH latency"
    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

echo "== latency best-effort: ddsz then FastDDS"
latency_ddsz "$DOMAIN" 0
latency_fastdds "$((DOMAIN + 1))" 0
echo "== latency reliable: ddsz then FastDDS"
latency_ddsz "$((DOMAIN + 2))" 1
latency_fastdds "$((DOMAIN + 3))" 1

throughput_fastdds() {
    local d=$1 bytes=$2
    FASTDDS_UDP_ONLY=1 /tmp/fastdds_bench throughput-sub $((SECONDS_TO_RUN + 4)) "$d" "$bytes" >/tmp/fastdds_bench_sub.log 2>&1 &
    local pid=$!
    sleep 3
    FASTDDS_UDP_ONLY=1 /tmp/fastdds_bench throughput-pub "$SECONDS_TO_RUN" "$d" "$bytes" 2>&1 | grep "FASTDDS_BENCH throughput-pub"
    wait $pid || true
    grep "FASTDDS_BENCH throughput-sub" /tmp/fastdds_bench_sub.log
}

throughput_ddsz() {
    local d=$1 bytes=$2 batch=$3
    ./zig-out/bin/ddsz-bench sub "$d" $((SECONDS_TO_RUN + 4)) >/tmp/ddsz_bench_sub.log 2>&1 &
    local pid=$!
    sleep 2
    ./zig-out/bin/ddsz-bench pub "$d" "$SECONDS_TO_RUN" "$bytes" "$batch" 2>&1 | grep "PUB"
    wait $pid || true
    grep "SUB" /tmp/ddsz_bench_sub.log
}

for spec in "256 0" "1024 1" "4096 2"; do
    bytes=${spec%% *}
    offset=${spec##* }
    echo "== throughput ${bytes} B, batch 1: ddsz then FastDDS"
    throughput_ddsz "$((DOMAIN + 4 + offset * 2))" "$bytes" 1
    throughput_fastdds "$((DOMAIN + 5 + offset * 2))" "$bytes"
done

echo "== throughput 256 B, ddsz batch 28"
throughput_ddsz "$((DOMAIN + 20))" 256 28
