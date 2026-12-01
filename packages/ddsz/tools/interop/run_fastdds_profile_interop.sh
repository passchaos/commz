#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
FASTDDS3_PREFIX=${FASTDDS3_PREFIX:-/tmp/ddsz-fastdds-reference/install}
FASTCDR2_PREFIX=${FASTCDR2_PREFIX:-/tmp/ddsz-fastcdr-reference/install}
DOMAIN=${1:-180}
SECONDS_TO_RUN=${2:-6}
GEN=$(mktemp -d /tmp/ddsz-fastdds-profile.XXXXXX)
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
if [[ -z "$TOOL" ]]; then
    zig build >/dev/null
    TOOL=./zig-out/bin/ddsz-tool
fi
[[ -x "$TOOL" ]]
cmake -S tools/interop/fastcdr_profile -B "$GEN/build" -DCMAKE_BUILD_TYPE=Release \
    "-DCMAKE_PREFIX_PATH=$FASTDDS3_PREFIX;$FASTCDR2_PREFIX;/opt/ros/humble" >/dev/null
cmake --build "$GEN/build" -j 2 >/dev/null
g++ -O2 -std=c++17 -I"$FASTCDR2_PREFIX/include" tools/interop/fastcdr_profile/oracle.cpp "$FASTCDR2_PREFIX/lib/libfastcdr.a" -o "$GEN/oracle"
mkdir "$GEN/oracles" "$GEN/type-oracles"
"$GEN/oracle" "$GEN/oracles"
for file in src/cdr/testdata/fastcdr_profile/*.bin; do cmp "$file" "$GEN/oracles/$(basename "$file")"; done
for kind in final mutable; do
    SUFFIX=
    if [[ "$kind" == mutable ]]; then SUFFIX=-mutable; fi
    "$TOOL" "subscribe-profile$SUFFIX" "$DOMAIN" "$SECONDS_TO_RUN" >"$GEN/ddsz-sub.log" 2>&1 &
    PEER_PID=$!
    sleep 1
    DDSZ_PROFILE_ORACLES="$GEN/type-oracles" "$GEN/build/fastdds-profile" pub "$kind" "$((SECONDS_TO_RUN - 1))" "$DOMAIN"
    wait "$PEER_PID"
    PEER_PID=
    cat "$GEN/ddsz-sub.log"
    "$GEN/build/fastdds-profile" sub "$kind" "$SECONDS_TO_RUN" "$DOMAIN" >"$GEN/fastdds-sub.log" 2>&1 &
    PEER_PID=$!
    sleep 1
    "$TOOL" "publish-profile$SUFFIX" "$DOMAIN" "$((SECONDS_TO_RUN - 1))"
    wait "$PEER_PID"
    PEER_PID=
    cat "$GEN/fastdds-sub.log"
    echo "validated FastDDS 3.6.2 $kind profile exchange: PASS"
done

for file in src/dds/xtypes/testdata/fastdds_profile/*.bin; do
    cmp "$file" "$GEN/type-oracles/$(basename "$file")"
done
echo "validated FastDDS Complete/Minimal TypeObject oracles: PASS"
