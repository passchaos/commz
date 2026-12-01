#!/usr/bin/env bash
# Verify XCDR2 final-type serialization against CycloneDDS 0.10.5 in both
# directions. The sample type is a final struct (u32, u32, octet[8]) so the
# payload uses PLAIN_CDR2 (0x0007) and the XCDR2 4-byte 64-bit alignment cap.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
FIXTURES=tools/interop/cyclone_sample

zig build >/dev/null

for f in sample_pub sample_sub; do
    $CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
        "$FIXTURES/$f.c" "$FIXTURES/DdszSample.c" \
        -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
        -o "/tmp/cyclone_xcdr2_$f"
done

echo "== CycloneDDS XCDR2 subscriber <- ddsz XCDR2 publisher =="
CYCLONE_XCDR2=1 /tmp/cyclone_xcdr2_sample_sub ddsz/interop "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_xcdr2_sub.log 2>&1 &
SUB_PID=$!
sleep 1
DDSZ_XCDR2=1 ./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_xcdr2_pub.log 2>&1 || true
wait $SUB_PID || true
cat /tmp/cyclone_xcdr2_sub.log
if ! grep -q "SAMPLE_SUB received=[1-9].*wrong=0" /tmp/cyclone_xcdr2_sub.log; then
    echo "CycloneDDS XCDR2 subscriber interop: FAIL"
    exit 1
fi
echo "CycloneDDS XCDR2 subscriber interop: PASS"

echo "== ddsz XCDR2 subscriber <- CycloneDDS XCDR2 publisher =="
DDSZ_XCDR2=1 ./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_xcdr2_sub.log 2>&1 &
DDSZ_PID=$!
sleep 1
CYCLONE_XCDR2=1 /tmp/cyclone_xcdr2_sample_pub ddsz/interop "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_xcdr2_pub.log 2>&1 || true
wait $DDSZ_PID || true
cat /tmp/ddsz_xcdr2_sub.log
if ! grep -q "received=[1-9].*wrong=0.*matched_writers=1" /tmp/ddsz_xcdr2_sub.log; then
    echo "ddsz XCDR2 subscriber interop: FAIL"
    exit 1
fi
echo "ddsz XCDR2 subscriber interop: PASS"

echo "== ddsz XCDR1 reader must not match a CycloneDDS XCDR2-only writer =="
./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_xcdr1_sub.log 2>&1 &
DDSZ_PID=$!
sleep 1
CYCLONE_XCDR2=1 /tmp/cyclone_xcdr2_sample_pub ddsz/interop "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_xcdr2_pub_neg.log 2>&1 || true
wait $DDSZ_PID || true
cat /tmp/ddsz_xcdr1_sub.log
if ! grep -q "received=0 .*matched_writers=0" /tmp/ddsz_xcdr1_sub.log; then
    echo "XCDR1/XCDR2 non-match interop: FAIL (unexpected match or samples)"
    exit 1
fi
echo "XCDR1/XCDR2 non-match interop: PASS"
