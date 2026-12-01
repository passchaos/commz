#!/usr/bin/env bash
# Verify IPv6 multicast SPDP without IPv4 multicast.
#
# Both participants use a link-local IPv6 address on a multicast-capable
# interface, join ff02::ffff:efff:1, and disable IPv4 multicast. Discovery
# must therefore happen over the IPv6 group; SEDP and user data then use the
# peers' IPv6 unicast locators.
set -euo pipefail
cd "$(dirname "$0")/../.."

DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}

zig build >/dev/null

ADDR=$(python3 - <<'PY'
import socket, struct
group = socket.inet_pton(socket.AF_INET6, 'ff02::ffff:efff:1')
for line in open('/proc/net/if_inet6'):
    parts = line.split()
    if len(parts) < 2:
        continue
    ifindex = int(parts[1], 16)
    if ifindex == 1:  # loopback does not route IPv6 multicast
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
    print(addr)
    break
PY
)
if [ -z "$ADDR" ]; then
    echo "No multicast-capable IPv6 interface found"
    exit 1
fi
echo "IPv6 multicast interface address: $ADDR"

export DDSZ_IP6="$ADDR"
export DDSZ_MULTICAST6=1
export DDSZ_NO_MULTICAST=1

./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_v6mc_sub.log 2>&1 &
SUB_PID=$!
sleep 1
./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_v6mc_pub.log 2>&1 || true
wait $SUB_PID || true

tail -2 /tmp/ddsz_v6mc_sub.log
grep -E "matched|done" /tmp/ddsz_v6mc_pub.log | tail -2 || true
if ! grep -q "received=[1-9]" /tmp/ddsz_v6mc_sub.log; then
    echo "IPv6 multicast interop: FAIL (no samples)"
    exit 1
fi
if ! grep -q "matched=1" /tmp/ddsz_v6mc_pub.log && ! grep -q "done" /tmp/ddsz_v6mc_pub.log; then
    echo "IPv6 multicast interop: FAIL (publisher did not run)"
    exit 1
fi
echo "IPv6 multicast interop: PASS"
