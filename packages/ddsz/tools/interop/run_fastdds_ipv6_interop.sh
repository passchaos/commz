#!/usr/bin/env bash
# Verify IPv6 multicast SPDP and user data interoperability with FastDDS.
#
# FastDDS 2.6 defaults to the global-scope group ff1e::ffff:efff:1 and derives
# IPv6 unicast locators from ::1, so the fixture is configured with an explicit
# UDPv6 transport profile: the ddsz link-local group ff02::ffff:efff:1 and the
# interface's link-local address as metatraffic/default unicast locator.
# ddsz disables IPv4 multicast, so discovery must happen over IPv6.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_bitset.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_bitset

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

BASE=$((7400 + 250 * DOMAIN))
META_MC=$BASE
DEFAULT_MC=$((BASE + 1))
META_UC=$((BASE + 10))
DEFAULT_UC=$((BASE + 11))

cat >/tmp/fastdds_ipv6_interop.xml <<XML
<?xml version="1.0" encoding="UTF-8" ?>
<dds xmlns="http://www.eprosima.com/XMLSchemas/fastRTPS_Profiles">
  <profiles>
    <transport_descriptors>
      <transport_descriptor>
        <transport_id>udpv6</transport_id>
        <type>UDPv6</type>
        <interfaceWhiteList>
          <address>${ADDR}</address>
        </interfaceWhiteList>
      </transport_descriptor>
    </transport_descriptors>
    <participant profile_name="ipv6" is_default_profile="true">
      <rtps>
        <userTransports>
          <transport_id>udpv6</transport_id>
        </userTransports>
        <useBuiltinTransports>false</useBuiltinTransports>
        <builtin>
          <metatrafficMulticastLocatorList>
            <locator>
              <udpv6>
                <port>${META_MC}</port>
                <address>ff02::ffff:efff:1</address>
              </udpv6>
            </locator>
          </metatrafficMulticastLocatorList>
          <metatrafficUnicastLocatorList>
            <locator>
              <udpv6>
                <port>${META_UC}</port>
                <address>${ADDR}</address>
              </udpv6>
            </locator>
          </metatrafficUnicastLocatorList>
        </builtin>
        <defaultUnicastLocatorList>
          <locator>
            <udpv6>
              <port>${DEFAULT_UC}</port>
              <address>${ADDR}</address>
            </udpv6>
          </locator>
        </defaultUnicastLocatorList>
        <defaultMulticastLocatorList>
          <locator>
            <udpv6>
              <port>${DEFAULT_MC}</port>
              <address>ff02::ffff:efff:1</address>
            </udpv6>
          </locator>
        </defaultMulticastLocatorList>
      </rtps>
    </participant>
  </profiles>
</dds>
XML

export FASTRTPS_DEFAULT_PROFILES_FILE=/tmp/fastdds_ipv6_interop.xml
export FASTDDS_PROFILE=ipv6
export DDSZ_IP6="$ADDR"
export DDSZ_MULTICAST6=1
export DDSZ_NO_MULTICAST=1

echo "== FastDDS IPv6 subscriber <- ddsz IPv6 publisher =="
/tmp/fastdds_bitset sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_ipv6_sub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool publish-bitset "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_ipv6_pub.log 2>&1 || true
wait $FASTDDS_PID || true
grep "FASTDDS_BITSET_SUB" /tmp/fastdds_ipv6_sub.log || true
if ! grep -q "FASTDDS_BITSET_SUB received=[1-9]" /tmp/fastdds_ipv6_sub.log; then
    echo "FastDDS IPv6 subscriber interop: FAIL"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/fastdds_ipv6_sub.log; then
    echo "FastDDS IPv6 subscriber interop: FAIL (payload mismatch)"
    exit 1
fi
echo "FastDDS IPv6 subscriber interop: PASS"

echo "== ddsz IPv6 subscriber <- FastDDS IPv6 publisher =="
/tmp/fastdds_bitset pub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_ipv6_pub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool subscribe-bitset "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_ipv6_sub.log 2>&1 || true
wait $FASTDDS_PID || true
tail -2 /tmp/ddsz_ipv6_sub.log
if ! grep -q "bitset received=[1-9]" /tmp/ddsz_ipv6_sub.log; then
    echo "ddsz IPv6 subscriber interop: FAIL"
    exit 1
fi
if ! grep -q "wrong=0" /tmp/ddsz_ipv6_sub.log; then
    echo "ddsz IPv6 subscriber interop: FAIL (payload mismatch)"
    exit 1
fi
echo "ddsz IPv6 subscriber interop: PASS"
