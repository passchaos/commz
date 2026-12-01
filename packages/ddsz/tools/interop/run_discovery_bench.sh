#!/usr/bin/env bash
# Compare discovery convergence: two participants in one process, one writer
# and one reader, time until both report a matched endpoint.
#
# ddsz is measured twice: with the background event thread (`discovery`) and
# with the calling thread driving the event loop (`discovery-sync`), which
# isolates protocol convergence from thread-scheduling latency.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
CC=${CC:-gcc}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-123}
RUNS=${2:-10}

# Benchmarks must compare optimized builds; the default `zig build` is Debug.
if [ "${DDSZ_SKIP_BUILD:-0}" != 1 ]; then
    zig build -Doptimize=ReleaseFast >/dev/null
fi
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_discovery_bench.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_discovery_bench
$CC -O2 -I"$CYCLONEDDS_PREFIX/include" tools/interop/cyclone_discovery_bench.c \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_discovery_bench

echo "== ddsz (background event thread) =="
for _ in $(seq 1 "$RUNS"); do
    ./zig-out/bin/ddsz-bench discovery "$DOMAIN" 2>&1 | grep RESULT
    sleep 0.2
done

echo "== ddsz (single-threaded step) =="
for _ in $(seq 1 "$RUNS"); do
    ./zig-out/bin/ddsz-bench discovery-sync "$DOMAIN" 2>&1 | grep RESULT
    sleep 0.2
done

echo "== FastDDS 2.6.11 =="
# Fresh process per run: FastDDS's participant factory accumulates state when
# participants are recreated in the same process, which inflates later runs.
for _ in $(seq 1 "$RUNS"); do
    /tmp/fastdds_discovery_bench "$((DOMAIN + 1))" 1 2>/dev/null | grep "matched_ms="
    sleep 0.2
done

echo "== CycloneDDS 0.10.5 =="
for _ in $(seq 1 "$RUNS"); do
    /tmp/cyclone_discovery_bench "$((DOMAIN + 2))" 1 2>/dev/null | grep "matched_ms="
    sleep 0.2
done
