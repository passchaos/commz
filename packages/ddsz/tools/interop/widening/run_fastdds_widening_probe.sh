#!/usr/bin/env bash
# Probe whether FastDDS 3.6.2 matches endpoints whose structs differ only by
# a primitive widening (writer int8, reader int16) under the same type name.
#
# The probe registers a dynamic struct named WidenProbe with one member `v`
# in two processes. The reader uses int16, the writer int8. FastDDS matches
# endpoints by exact TypeIdentifier equality, so the expected result is
# NO_MATCH. The same-kind control must match and deliver data.
set -euo pipefail
cd "$(dirname "$0")/../../.."

FASTDDS3_PREFIX=${FASTDDS3_PREFIX:-/tmp/ddsz-fastdds-reference/install}
FASTCDR_PREFIX=${FASTCDR_PREFIX:-/tmp/ddsz-fastcdr-reference/install}
DOMAIN=${1:-231}

GEN=$(mktemp -d /tmp/ddsz-widening-probe.XXXXXX)
trap 'rm -rf "$GEN"' EXIT

g++ -std=c++17 -O2 -o "$GEN/widen_probe" tools/interop/widening/widen_probe.cpp \
    -I"$FASTDDS3_PREFIX/include" -I"$FASTCDR_PREFIX/include" \
    -L"$FASTDDS3_PREFIX/lib" -L"$FASTCDR_PREFIX/lib" \
    -lfastdds -lfastcdr -lpthread -Wl,-rpath,"$FASTDDS3_PREFIX/lib"

run_case() {
    local name=$1 writer_kind=$2 reader_kind=$3 expect=$4
    "$GEN/widen_probe" reader "$reader_kind" "$DOMAIN" >"$GEN/reader.log" 2>&1 &
    local reader_pid=$!
    sleep 0.5
    set +e
    "$GEN/widen_probe" writer "$writer_kind" "$DOMAIN" >"$GEN/writer.log" 2>&1
    local writer_rc=$?
    wait "$reader_pid"
    local reader_rc=$?
    set -e
    echo "== $name: writer=$writer_kind reader=$reader_kind writer_exit=$writer_rc reader_exit=$reader_rc =="
    cat "$GEN/writer.log" "$GEN/reader.log"
    case "$expect" in
        no_match)
            if [[ $writer_rc -ne 10 || $reader_rc -ne 10 ]]; then
                echo "expected NO_MATCH for $name"
                return 1
            fi
            ;;
        match)
            if [[ $writer_rc -ne 0 || $reader_rc -ne 0 ]] || ! grep -q "RECEIVED" "$GEN/reader.log"; then
                echo "expected matched data for $name"
                return 1
            fi
            ;;
    esac
}

run_case "widening int8 -> int16" int8 int16 no_match
run_case "control int16 -> int16" int16 int16 match
echo "FastDDS 3.6.2 widening probe: PASS"
