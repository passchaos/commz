#!/usr/bin/env bash
# Verify ddsz content-filtered readers against a FastDDS publisher.
# Two reader paths are exercised: a reader-level filter (setContentFilter)
# and a DDS ContentFilteredTopic entity. Both advertise
# PID_CONTENT_FILTER_PROPERTY in SEDP and filter locally; FastDDS must
# accept the reader proxy data and match it.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_interop

run_case() {
    local label=$1
    local cft_name=$2
    local pub_log="/tmp/fastdds_cf_${label}_pub.log"
    local sub_log="/tmp/ddsz_cf_${label}_sub.log"

    /tmp/fastdds_interop pub "$SECONDS_TO_RUN" "$DOMAIN" >"$pub_log" 2>&1 &
    local pub_pid=$!
    sleep 2
    if [ -n "$cft_name" ]; then
        DDSZ_CONTENT_FILTER='seq > 100' DDSZ_CONTENT_FILTER_TOPIC="$cft_name" \
            ./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >"$sub_log" 2>&1 || true
    else
        DDSZ_CONTENT_FILTER='seq > 100' \
            ./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >"$sub_log" 2>&1 || true
    fi
    wait "$pub_pid" || true

    cat "$pub_log"
    echo "--- ddsz filtered reader ($label) ---"
    cat "$sub_log"

    local received min_seq
    received=$(sed -n 's/.*received=\([0-9]*\).*/\1/p' "$sub_log" | tail -1)
    min_seq=$(sed -n 's/.*min_seq=\([0-9]*\).*/\1/p' "$sub_log" | tail -1)
    if [ -z "$received" ] || [ "$received" -eq 0 ]; then
        echo "FastDDS content filter interop ($label): FAIL (no samples received)"
        return 1
    fi
    if [ -z "$min_seq" ] || [ "$min_seq" -le 100 ]; then
        echo "FastDDS content filter interop ($label): FAIL (min_seq=${min_seq:-unknown} <= 100)"
        return 1
    fi
    echo "FastDDS content filter interop ($label): PASS (received=$received min_seq=$min_seq)"
}

run_case reader-filter ""
run_case content-filtered-topic "ddsz/interop-filtered"
echo "FastDDS content filter interop: PASS (both reader paths)"
