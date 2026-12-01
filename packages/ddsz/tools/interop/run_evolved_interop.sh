#!/usr/bin/env bash
# Verify appendable type evolution against CycloneDDS 0.10.5.
#
# V2 adds `@default(9) long second` to the V1 type. CycloneDDS matches the
# evolution in both directions and zero-fills the added member; ddsz matches
# it and fills the declared default. The same `demo::Evolved` type name is
# used on both sides.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
ROS_PREFIX=${ROS_PREFIX:-/opt/ros/humble}
IDLC=${IDLC:-$ROS_PREFIX/bin/idlc}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}
FIXTURES=tools/interop/evolved
GEN=/tmp/ddsz_evolved

zig build >/dev/null

rm -rf "$GEN"
mkdir -p "$GEN/v1" "$GEN/v2"
cp "$FIXTURES/v1/Evolved.idl" "$GEN/v1/"
cp "$FIXTURES/v2/Evolved.idl" "$GEN/v2/"
(cd "$GEN/v1" && "$IDLC" Evolved.idl >/dev/null 2>&1)
(cd "$GEN/v2" && "$IDLC" Evolved.idl >/dev/null 2>&1)

for version in v1 v2; do
    extra=()
    if [ "$version" = v2 ]; then extra=(-DHAS_SECOND); fi
    for kind in pub sub; do
        $CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$GEN/$version" \
            "$FIXTURES/evolved_$kind.c" "$GEN/$version/Evolved.c" \
            "${extra[@]}" \
            -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
            -o "/tmp/cyclone_evolved_${kind}_$version"
    done
done

echo "== ddsz V2 subscriber <- CycloneDDS V1 publisher =="
./zig-out/bin/ddsz-tool subscribe-evolved-v2 "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_evolved_v2.log 2>&1 &
SUB_PID=$!
sleep 1
/tmp/cyclone_evolved_pub_v1 "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/cyclone_evolved_v1.log 2>&1 || true
wait $SUB_PID || true
cat /tmp/cyclone_evolved_v1.log /tmp/ddsz_evolved_v2.log
if ! grep -q "evolved-v2 sub received=[1-9].*wrong=0.*second=9" /tmp/ddsz_evolved_v2.log; then
    echo "ddsz evolved subscriber interop: FAIL"
    exit 1
fi
echo "ddsz evolved subscriber interop: PASS"

echo "== CycloneDDS V2 subscriber <- ddsz V1 publisher =="
/tmp/cyclone_evolved_sub_v2 "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/cyclone_evolved_sub_v2.log 2>&1 &
SUB_PID=$!
sleep 1
./zig-out/bin/ddsz-tool publish-evolved-v1 "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_evolved_v1_pub.log 2>&1 || true
wait $SUB_PID || true
cat /tmp/ddsz_evolved_v1_pub.log /tmp/cyclone_evolved_sub_v2.log
if ! grep -q "EVOLVED_SUB got=[1-9].*wrong=0" /tmp/cyclone_evolved_sub_v2.log; then
    echo "CycloneDDS evolved subscriber interop: FAIL"
    exit 1
fi
echo "CycloneDDS evolved subscriber interop: PASS"

echo "== ddsz V1 subscriber <- CycloneDDS V2 publisher =="
./zig-out/bin/ddsz-tool subscribe-evolved-v1 "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_evolved_v1.log 2>&1 &
SUB_PID=$!
sleep 1
/tmp/cyclone_evolved_pub_v2 "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/cyclone_evolved_v2_pub.log 2>&1 || true
wait $SUB_PID || true
cat /tmp/cyclone_evolved_v2_pub.log /tmp/ddsz_evolved_v1.log
if ! grep -q "evolved-v1 sub received=[1-9].*wrong=0" /tmp/ddsz_evolved_v1.log; then
    echo "ddsz evolved V1 subscriber interop: FAIL"
    exit 1
fi
echo "ddsz evolved V1 subscriber interop: PASS"
