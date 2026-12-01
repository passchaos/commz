#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
FASTCDR2_PREFIX=${FASTCDR2_PREFIX:-/tmp/ddsz-fastcdr-reference/install}
BEFORE_REF=${BEFORE_REF:-e6615d5}
RESULTS_PATH=${RESULTS_PATH:-/tmp/ddsz-collections-bench.json}
GEN=$(mktemp -d /tmp/ddsz-collections-bench.XXXXXX)
trap 'rm -rf "$GEN"' EXIT
python3 - "$BEFORE_REF" "$GEN/before" <<'PY'
import pathlib, subprocess, sys
ref, directory = sys.argv[1:]
paths = subprocess.check_output(['git', 'ls-tree', '-r', '--name-only', ref,
    'src/cdr.zig', 'src/cdr/', 'src/dds/xtypes.zig', 'src/dds/xtypes/'], text=True).splitlines()
for path in paths:
    target = pathlib.Path(directory) / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(subprocess.check_output(['git', 'show', ref + ':' + path]))
PY
for kind in before current; do
    CODEC=src/cdr.zig
    if [[ "$kind" == before ]]; then CODEC="$GEN/before/src/cdr.zig"; fi
    zig build-exe -OReleaseFast -lc --dep cdr -Mroot=tools/interop/collections/codec_bench.zig \
        -OReleaseFast -Mcdr="$CODEC" -femit-bin="$GEN/$kind.bin"
done
g++ -O3 -std=c++17 -I"$FASTCDR2_PREFIX/include" tools/interop/collections/codec_bench.cpp \
    "$FASTCDR2_PREFIX/lib/libfastcdr.a" -o "$GEN/fastcdr"
python3 tools/interop/collections/benchmark.py --before "$GEN/before.bin" --current "$GEN/current.bin" \
    --fastcdr "$GEN/fastcdr" --before-ref "$BEFORE_REF" --output "$RESULTS_PATH"
echo "Full wire-byte comparison and benchmark: PASS ($RESULTS_PATH)"
