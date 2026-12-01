#!/usr/bin/env bash
# Verify RTPS-over-TCP interoperability with Eclipse CycloneDDS 0.10.5.
#
# Both directions use a TCP-only CycloneDDS participant with a unicast
# bootstrap peer pointing at the ddsz listener. No UDP multicast is used.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
TCP_PORT=${TCP_PORT:-$((7800 + DOMAIN))}
FIXTURES=tools/interop/cyclone_sample

zig build >/dev/null

$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/sample_pub.c" "$FIXTURES/DdszSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_tcp_pub
$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/sample_sub.c" "$FIXTURES/DdszSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_tcp_sub

cat > /tmp/cdds_tcp_peer.xml <<EOF
<?xml version="1.0" encoding="UTF-8" ?>
<CycloneDDS xmlns="https://cdds.io/config">
  <Domain id="any">
    <General>
      <Transport>tcp</Transport>
      <AllowMulticast>false</AllowMulticast>
    </General>
    <Discovery>
      <Peers><Peer address="127.0.0.1:${TCP_PORT}"/></Peers>
    </Discovery>
  </Domain>
</CycloneDDS>
EOF

echo "== CycloneDDS TCP subscriber <- ddsz TCP publisher =="
DDSZ_IP=127.0.0.1 DDSZ_TCP_PORT="$TCP_PORT" DDSZ_TCP_ONLY=1 \
    ./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_tcp_pub.log 2>&1 &
DDSZ_PID=$!
sleep 1
CYCLONEDDS_URI=file:///tmp/cdds_tcp_peer.xml \
    /tmp/cyclone_tcp_sub ddsz/interop "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_tcp_sub.log 2>&1 || true
wait $DDSZ_PID || true
cat /tmp/cyclone_tcp_sub.log
if ! grep -q "SAMPLE_SUB received=[1-9]" /tmp/cyclone_tcp_sub.log; then
    echo "CycloneDDS TCP subscriber interop: FAIL"
    exit 1
fi
echo "CycloneDDS TCP subscriber interop: PASS"

echo "== ddsz TCP subscriber <- CycloneDDS TCP publisher =="
DDSZ_IP=127.0.0.1 DDSZ_TCP_PORT="$TCP_PORT" DDSZ_TCP_ONLY=1 \
    ./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_tcp_sub.log 2>&1 &
DDSZ_PID=$!
sleep 1
CYCLONEDDS_URI=file:///tmp/cdds_tcp_peer.xml \
    /tmp/cyclone_tcp_pub ddsz/interop "$((SECONDS_TO_RUN - 1))" "$DOMAIN" >/tmp/cyclone_tcp_pub.log 2>&1 || true
wait $DDSZ_PID || true
cat /tmp/ddsz_tcp_sub.log
if ! grep -q "received=[1-9]" /tmp/ddsz_tcp_sub.log; then
    echo "ddsz TCP subscriber interop: FAIL"
    exit 1
fi
echo "ddsz TCP subscriber interop: PASS"
