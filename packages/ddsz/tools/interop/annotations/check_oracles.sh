#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
FASTDDS3_PREFIX=${FASTDDS3_PREFIX:-/tmp/ddsz-fastdds-reference/install}
FASTCDR2_PREFIX=${FASTCDR2_PREFIX:-/tmp/ddsz-fastcdr-reference/install}
GEN=$(mktemp -d /tmp/ddsz-annotations-oracle.XXXXXX)
trap 'rm -rf "$GEN"' EXIT
g++ -O2 -std=c++17 -I"$FASTDDS3_PREFIX/include" -I"$FASTCDR2_PREFIX/include" \
    tools/interop/annotations/oracle.cpp "$FASTCDR2_PREFIX/lib/libfastcdr.a" \
    -L"$FASTDDS3_PREFIX/lib" -lfastdds -Wl,-rpath,"$FASTDDS3_PREFIX/lib" -o "$GEN/oracle"
"$GEN/oracle" "$GEN"
for file in src/dds/xtypes/testdata/annotations/*.bin; do cmp "$file" "$GEN/$(basename "$file")"; done
echo "FastDDS annotation TypeObject and literal-value oracles: PASS"
