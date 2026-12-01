#!/usr/bin/env bash
# Verify multicast-less UDP interoperability with Eclipse CycloneDDS 0.10.5.
# Both participants have multicast disabled and know each other's unicast
# metatraffic port through explicit initial peers.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-20}
SECONDS_TO_RUN=${2:-8}
DDSZ_ID=${DDSZ_ID:-5}
CY_ID=${CY_ID:-6}
BASE=$((7400 + 250 * DOMAIN))
DDSZ_META=$((BASE + 10 + 2 * DDSZ_ID))
CY_META=$((BASE + 10 + 2 * CY_ID))
FIXTURES=tools/interop/cyclone_sample

zig build >/dev/null

$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/sample_pub.c" "$FIXTURES/DdszSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_ucast_pub
$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/sample_sub.c" "$FIXTURES/DdszSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_ucast_sub

cat > /tmp/cdds_ucast.xml <<XML
<?xml version="1.0" encoding="UTF-8" ?>
<CycloneDDS xmlns="https://cdds.io/config">
  <Domain id="any">
    <General>
      <AllowMulticast>false</AllowMulticast>
    </General>
    <Discovery>
      <ParticipantIndex>${CY_ID}</ParticipantIndex>
      <Peers><Peer address="127.0.0.1:${DDSZ_META}"/></Peers>
    </Discovery>
  </Domain>
</CycloneDDS>
XML

echo "== CycloneDDS unicast subscriber <- ddsz unicast publisher =="
DDSZ_IP=127.0.0.1 DDSZ_PARTICIPANT_ID="$DDSZ_ID" DDSZ_NO_MULTICAST=1 \
    DDSZ_UDP_PEER="127.0.0.1:${CY_META}" \
    ./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_ucast_pub.log 2>&1 &
DDSZ_PID=$!
sleep 1
CYCLONEDDS_URI=file:///tmp/cdds_ucast.xml \
    /tmp/cyclone_ucast_sub ddsz/interop "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_ucast_sub.log 2>&1 || true
wait $DDSZ_PID || true
cat /tmp/cyclone_ucast_sub.log
if ! grep -q "SAMPLE_SUB received=[1-9]" /tmp/cyclone_ucast_sub.log; then
    echo "CycloneDDS unicast subscriber interop: FAIL"
    exit 1
fi
echo "CycloneDDS unicast subscriber interop: PASS"

echo "== ddsz unicast subscriber <- CycloneDDS unicast publisher =="
DDSZ_IP=127.0.0.1 DDSZ_PARTICIPANT_ID="$DDSZ_ID" DDSZ_NO_MULTICAST=1 \
    DDSZ_UDP_PEER="127.0.0.1:${CY_META}" \
    ./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_ucast_sub.log 2>&1 &
DDSZ_PID=$!
sleep 1
CYCLONEDDS_URI=file:///tmp/cdds_ucast.xml \
    /tmp/cyclone_ucast_pub ddsz/interop "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_ucast_pub.log 2>&1 || true
wait $DDSZ_PID || true
cat /tmp/ddsz_ucast_sub.log
if ! grep -q "received=[1-9]" /tmp/ddsz_ucast_sub.log; then
    echo "ddsz unicast subscriber interop: FAIL"
    exit 1
fi
echo "ddsz unicast subscriber interop: PASS"
