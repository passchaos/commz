#!/usr/bin/env bash
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
cd "$repo"
: "${COMMZ_BUILD_JOBS:=2}"
: "${COMMZ_INTEROP_DOMAIN:=0}"
: "${COMMZ_INTEROP_SECONDS:=5}"
case "${1:-quick}" in
    quick)
        zig build fmt-check -j"$COMMZ_BUILD_JOBS"
        zig build test fuzz -j"$COMMZ_BUILD_JOBS" --summary all
        for package in ipc discovery device ros2-client; do
            (cd "packages/$package" && zig build test -j"$COMMZ_BUILD_JOBS" --summary all)
        done
        (cd packages/ddsz && zig build test-recovery -j"$COMMZ_BUILD_JOBS" --summary all && zig build test -Dtest-filter="batch progress" -j"$COMMZ_BUILD_JOBS" --summary all)
        (cd packages/ddsz && zig build test-vail-link -Doptimize=ReleaseFast -j"$COMMZ_BUILD_JOBS" --summary all)
        (cd packages/ddsz/bench/protocol && python3 -B -m unittest -q benchmark_tests fragment_relay_tests)
        ;;
    dds)
        cd packages/ddsz
        zig build test-all -Doptimize=ReleaseFast -j"$COMMZ_BUILD_JOBS" --summary all
        ;;
    interop)
        cd packages/ddsz
        tools/interop/run_all.sh "$COMMZ_INTEROP_DOMAIN" "$COMMZ_INTEROP_SECONDS"
        ;;
    hardware)
        cd packages/device
        zig build test -j"$COMMZ_BUILD_JOBS" --summary all
        ;;
    *)
        printf 'usage: %s [quick|dds|interop|hardware]\n' "$0" >&2
        exit 2
        ;;
esac
