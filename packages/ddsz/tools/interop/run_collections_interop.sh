#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
FASTCDR2_PREFIX=${FASTCDR2_PREFIX:-/tmp/ddsz-fastcdr-reference/install}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}
GEN=$(mktemp -d /tmp/ddsz-collections.XXXXXX)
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
FIXTURES=tools/interop/collections
zig build >/dev/null
for name in Collections Maps; do "$CYCLONEDDS_PREFIX/bin/idlc" -o "$GEN" "$FIXTURES/$name.idl"; done
gcc -O2 -Wall -Wextra -Werror -I"$CYCLONEDDS_PREFIX/include" -I"$GEN" "$FIXTURES/cyclone_oracle.c" "$GEN/Collections.c" "$GEN/Maps.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" -o "$GEN/cyclone-oracle"
g++ -O3 -std=c++17 -Wall -Wextra -Werror -I"$FASTCDR2_PREFIX/include" "$FIXTURES/fastcdr_oracle.cpp" "$FASTCDR2_PREFIX/lib/libfastcdr.a" -o "$GEN/fastcdr-oracle"
mkdir -p "$GEN/oracles"
"$GEN/cyclone-oracle" "$GEN/oracles"
"$GEN/fastcdr-oracle" "$GEN/oracles"
for file in src/cdr/testdata/collections/*.bin; do cmp "$file" "$GEN/oracles/$(basename "$file")"; done
python3 tools/interop/autoid/extract_oracles.py "$GEN/Collections.c" "$GEN/oracles"
./zig-out/bin/ddsz-idlc "$FIXTURES/Collections.idl" -o "$GEN/types.zig"
cmp "$GEN/types.zig" "$FIXTURES/types.zig"
cp "$FIXTURES/generated_test.zig" "$GEN/generated_test.zig"
zig test -OReleaseFast --dep ddsz -Mroot="$GEN/generated_test.zig" \
    -OReleaseFast --dep vail -Mddsz=src/ddsz.zig -OReleaseFast --dep vort -Mvail=../vail/src/root.zig \
    -OReleaseFast --dep vail_archive_crypto -Mvort=../vort/src/root.zig -OReleaseFast -Mvail_archive_crypto=../vail/archive_crypto/src/root.zig
for kind in final mutable; do
    SUFFIX=
    DEFINE=
    if [[ "$kind" == mutable ]]; then SUFFIX=-mutable; DEFINE=-DDDSZ_MUTABLE; fi
    gcc -O2 -Wall -Wextra -Werror $DEFINE -I"$CYCLONEDDS_PREFIX/include" -I"$GEN" "$FIXTURES/cyclone_peer.c" "$GEN/Collections.c" \
        -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" -o "$GEN/peer"
    ./zig-out/bin/ddsz-tool "subscribe-collections$SUFFIX" "$DOMAIN" "$SECONDS_TO_RUN" >"$GEN/ddsz-sub.log" 2>&1 &
    PEER_PID=$!
    sleep 1
    "$GEN/peer" pub "$((SECONDS_TO_RUN - 1))" "$DOMAIN"
    wait "$PEER_PID"
    PEER_PID=
    cat "$GEN/ddsz-sub.log"
    "$GEN/peer" sub "$SECONDS_TO_RUN" "$DOMAIN" >"$GEN/cyclone-sub.log" 2>&1 &
    PEER_PID=$!
    sleep 1
    ./zig-out/bin/ddsz-tool "publish-collections$SUFFIX" "$DOMAIN" "$((SECONDS_TO_RUN - 1))"
    wait "$PEER_PID"
    PEER_PID=
    cat "$GEN/cyclone-sub.log"
    echo "strict XCDR2 $kind collection exchange: PASS"
done
