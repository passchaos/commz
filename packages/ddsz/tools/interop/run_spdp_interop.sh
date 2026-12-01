#!/usr/bin/env bash
# Verify SPDP discovery against an Eclipse CycloneDDS participant.
# Requires the CycloneDDS C library and headers (ROS 2 Humble ships them).
set -euo pipefail
cd "$(dirname "$0")/../.."

CC=${CC:-gcc}
CYCLONE_PREFIX=${CYCLONE_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}

zig build >/dev/null
$CC -I"$CYCLONE_PREFIX/include" tools/interop/cyclone_list.c \
    -L"$CYCLONE_PREFIX/lib" -lddsc -Wl,-rpath,"$CYCLONE_PREFIX/lib" \
    -o /tmp/cyclone_list

./zig-out/bin/ddsz-tool announce "$DOMAIN" "$SECONDS_TO_RUN" >/tmp/ddsz_interop.log 2>&1 &
DDSZ_PID=$!
sleep 1
/tmp/cyclone_list "$DOMAIN" | tee /tmp/cyclone_interop.log
wait $DDSZ_PID || true

echo "--- ddsz view ---"
cat /tmp/ddsz_interop.log
if grep -q "participant key=5a5a" /tmp/cyclone_interop.log; then
    echo "SPDP interop: PASS (CycloneDDS discovered the ddsz participant)"
else
    echo "SPDP interop: FAIL (CycloneDDS did not discover the ddsz participant)"
    exit 1
fi
