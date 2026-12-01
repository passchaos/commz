#!/usr/bin/env bash
# Verify hash member ids, TypeObjects and XCDR2 bytes against CycloneDDS.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
IDLC=${IDLC:-$CYCLONEDDS_PREFIX/bin/idlc}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}
FIXTURES=tools/interop/autoid
GEN=$(mktemp -d /tmp/ddsz-autoid.XXXXXX)
SUB_PID=
cleanup() {
    if [[ -n "$SUB_PID" ]]; then
        kill "$SUB_PID" 2>/dev/null || true
        wait "$SUB_PID" 2>/dev/null || true
    fi
    rm -rf "$GEN"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ ! "$SECONDS_TO_RUN" =~ ^[0-9]+$ ]] || (( SECONDS_TO_RUN < 3 )); then
    echo "seconds must be at least 3" >&2
    exit 1
fi

zig build >/dev/null
for name in Hashed Ids; do
    "$IDLC" -o "$GEN" "$FIXTURES/$name.idl"
    python3 "$FIXTURES/extract_oracles.py" "$GEN/$name.c" "$GEN/oracles"
done
./zig-out/bin/ddsz-idlc "$FIXTURES/Hashed.idl" -o "$GEN/hashed.zig"
cmp "$GEN/hashed.zig" "$FIXTURES/hashed.zig"
./zig-out/bin/ddsz-idlc "$FIXTURES/Ids.idl" -o "$GEN/ids.zig"
cp "$FIXTURES/generated_test.zig" "$GEN/generated_test.zig"
zig test -OReleaseFast --dep ddsz -Mroot="$GEN/generated_test.zig" \
    -OReleaseFast --dep vail -Mddsz=src/ddsz.zig \
    -OReleaseFast --dep vort -Mvail=../vail/src/root.zig \
    -OReleaseFast --dep vail_archive_crypto -Mvort=../vort/src/root.zig \
    -OReleaseFast -Mvail_archive_crypto=../vail/archive_crypto/src/root.zig
"$CC" -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$GEN" \
    "$FIXTURES/payload_oracle.c" "$GEN/Hashed.c" "$GEN/Ids.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o "$GEN/payload-oracle"
"$GEN/payload-oracle" "$GEN/oracles"
for file in src/dds/xtypes/testdata/autoid/*.bin; do
    cmp "$file" "$GEN/oracles/$(basename "$file")"
done
echo "CycloneDDS TypeObject/TypeInformation and LE/BE payload oracles: PASS"

for kind in pub sub; do
    "$CC" -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$GEN" \
        "$FIXTURES/hashed_$kind.c" "$GEN/Hashed.c" \
        -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
        -o "$GEN/cyclone-$kind"
done

echo "== ddsz subscriber <- CycloneDDS autoid publisher =="
./zig-out/bin/ddsz-tool subscribe-autoid "$DOMAIN" "$SECONDS_TO_RUN" >"$GEN/ddsz-sub.log" 2>&1 &
SUB_PID=$!
sleep 1
"$GEN/cyclone-pub" ddsz/autoid "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >"$GEN/cyclone-pub.log" 2>&1
wait "$SUB_PID"
SUB_PID=
cat "$GEN/cyclone-pub.log" "$GEN/ddsz-sub.log"
grep -Eq 'autoid sub received=[1-9][0-9]* wrong=0 matched=[1-9]' "$GEN/ddsz-sub.log"
echo "ddsz autoid subscriber interop: PASS"

echo "== CycloneDDS subscriber <- ddsz autoid publisher (strict type equality) =="
"$GEN/cyclone-sub" ddsz/autoid "$SECONDS_TO_RUN" "$DOMAIN" >"$GEN/cyclone-sub.log" 2>&1 &
SUB_PID=$!
sleep 1
./zig-out/bin/ddsz-tool publish-autoid "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >"$GEN/ddsz-pub.log" 2>&1
wait "$SUB_PID"
SUB_PID=
cat "$GEN/ddsz-pub.log" "$GEN/cyclone-sub.log"
grep -Eq 'AUTOID_SUB got=[1-9][0-9]* wrong=0' "$GEN/cyclone-sub.log"
echo "CycloneDDS autoid subscriber interop: PASS"
