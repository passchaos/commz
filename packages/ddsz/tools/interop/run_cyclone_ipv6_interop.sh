#!/usr/bin/env bash
# Verify IPv6 multicast SPDP interoperability with Eclipse CycloneDDS 0.10.5.
#
# Both participants use a link-local IPv6 address on a multicast-capable
# interface. CycloneDDS runs with <Transport>udp6</Transport> and its IPv6
# SPDP group (ff02::ffff:239.255.0.1, the same 32 low bits as ddsz's
# ff02::ffff:efff:1); ddsz disables IPv4 multicast. Discovery must therefore
# happen over IPv6, and user data uses IPv6 unicast locators.
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONEDDS_PREFIX=${CYCLONEDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
FIXTURES=tools/interop/cyclone_sample

zig build >/dev/null

$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/sample_pub.c" "$FIXTURES/DdszSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_ipv6_pub
$CC -O2 -I"$CYCLONEDDS_PREFIX/include" -I"$FIXTURES" \
    "$FIXTURES/sample_sub.c" "$FIXTURES/DdszSample.c" \
    -L"$CYCLONEDDS_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONEDDS_PREFIX/lib" \
    -o /tmp/cyclone_ipv6_sub

INFO=$(python3 - <<'PY'
import socket, struct
group = socket.inet_pton(socket.AF_INET6, 'ff02::ffff:efff:1')
for line in open('/proc/net/if_inet6'):
    parts = line.split()
    if len(parts) < 6:
        continue
    ifindex = int(parts[1], 16)
    if ifindex == 1:
        continue
    addr = socket.inet_ntop(socket.AF_INET6, bytes.fromhex(parts[0]))
    probe = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    try:
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
        probe.bind(('::', 0))
        probe.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_JOIN_GROUP, group + struct.pack('I', ifindex))
    except OSError:
        probe.close()
        continue
    probe.close()
    print(addr, parts[5])
    break
PY
)
if [ -z "$INFO" ]; then
    echo "No multicast-capable IPv6 interface found"
    exit 1
fi
read -r ADDR IFACE <<<"$INFO"
echo "IPv6 interface: $IFACE ($ADDR)"

cat >/tmp/cdds_ipv6_interop.xml <<XML
<?xml version="1.0" encoding="UTF-8" ?>
<CycloneDDS xmlns="https://cdds.io/config">
  <Domain id="any">
    <General>
      <Interfaces><NetworkInterface name="${IFACE}"/></Interfaces>
      <Transport>udp6</Transport>
      <AllowMulticast>true</AllowMulticast>
    </General>
  </Domain>
</CycloneDDS>
XML

export DDSZ_IP6="$ADDR"
export DDSZ_MULTICAST6=1
export DDSZ_NO_MULTICAST=1
export CYCLONEDDS_URI=file:///tmp/cdds_ipv6_interop.xml

echo "== CycloneDDS IPv6 subscriber <- ddsz IPv6 publisher =="
/tmp/cyclone_ipv6_sub ddsz/interop "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_ipv6_sub.log 2>&1 &
CY_PID=$!
sleep 2
./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_ipv6_pub.log 2>&1 || true
wait $CY_PID || true
grep "SAMPLE_SUB" /tmp/cyclone_ipv6_sub.log || true
if ! grep -q "SAMPLE_SUB received=[1-9]" /tmp/cyclone_ipv6_sub.log; then
    echo "CycloneDDS IPv6 subscriber interop: FAIL"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/cyclone_ipv6_sub.log; then
    echo "CycloneDDS IPv6 subscriber interop: FAIL (payload mismatch)"
    exit 1
fi
echo "CycloneDDS IPv6 subscriber interop: PASS"

echo "== ddsz IPv6 subscriber <- CycloneDDS IPv6 publisher =="
/tmp/cyclone_ipv6_pub ddsz/interop "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/cyclone_ipv6_pub.log 2>&1 &
CY_PID=$!
sleep 2
./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_ipv6_sub.log 2>&1 || true
wait $CY_PID || true
tail -2 /tmp/ddsz_ipv6_sub.log
grep "SAMPLE_PUB" /tmp/cyclone_ipv6_pub.log || true
if ! grep -q "received=[1-9]" /tmp/ddsz_ipv6_sub.log; then
    echo "ddsz IPv6 subscriber interop: FAIL"
    exit 1
fi
echo "ddsz IPv6 subscriber interop: PASS"
