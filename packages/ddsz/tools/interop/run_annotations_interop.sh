#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
FASTDDS3_PREFIX=${FASTDDS3_PREFIX:-/tmp/ddsz-fastdds-reference/install}
FASTCDR2_PREFIX=${FASTCDR2_PREFIX:-/tmp/ddsz-fastcdr-reference/install}
DOMAIN=${1:-198}
SECONDS_TO_RUN=${2:-6}
GEN=$(mktemp -d /tmp/ddsz-annotations-peer.XXXXXX)
PEER_PID=
cleanup() {
    local status=$?
    if (( status != 0 )); then for file in "$GEN"/*.log; do [[ -f "$file" ]] && cat "$file"; done; fi
    if [[ -n "$PEER_PID" ]]; then kill "$PEER_PID" 2>/dev/null || true; wait "$PEER_PID" 2>/dev/null || true; fi
    rm -rf "$GEN"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
TOOL=${DDSZ_PROFILE_TOOL:-}
if [[ -z "$TOOL" ]]; then zig build >/dev/null; TOOL=./zig-out/bin/ddsz-tool; fi
cmake -S tools/interop/fastcdr_profile -B "$GEN/build" -DCMAKE_BUILD_TYPE=Release \
    "-DCMAKE_PREFIX_PATH=$FASTDDS3_PREFIX;$FASTCDR2_PREFIX;/opt/ros/humble" >/dev/null
cmake --build "$GEN/build" -j 2 >/dev/null
for kind in final mutable; do
    SUFFIX=
    if [[ "$kind" == mutable ]]; then SUFFIX=-mutable; fi
    "$TOOL" "subscribe-profile$SUFFIX" "$DOMAIN" "$SECONDS_TO_RUN" >"$GEN/ddsz-sub.log" 2>&1 &
    PEER_PID=$!
    sleep 1
    DDSZ_PROFILE_ANNOTATED=1 "$GEN/build/fastdds-profile" pub "$kind" "$((SECONDS_TO_RUN - 1))" "$DOMAIN"
    wait "$PEER_PID"; PEER_PID=
    cat "$GEN/ddsz-sub.log"
    DDSZ_PROFILE_ANNOTATED=1 "$GEN/build/fastdds-profile" sub "$kind" "$SECONDS_TO_RUN" "$DOMAIN" >"$GEN/sdk-sub.log" 2>&1 &
    PEER_PID=$!
    sleep 1
    "$TOOL" "publish-profile$SUFFIX" "$DOMAIN" "$((SECONDS_TO_RUN - 1))"
    wait "$PEER_PID"; PEER_PID=
    cat "$GEN/sdk-sub.log"
    echo "FastDDS annotated $kind profile exchange: PASS"
done
