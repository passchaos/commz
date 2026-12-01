#!/usr/bin/env bash
# Verify DDSI domain tag matching against an Eclipse CycloneDDS participant.
# CycloneDDS only discovers participants whose <Discovery><Tag> is identical
# (the empty tag is a value, not a wildcard), so ddsz must apply the same rule
# in both directions.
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

cyclone_uri() {
    local tag=$1
    if [ -n "$tag" ]; then
        printf '<CycloneDDS><Domain><Discovery><Tag>%s</Tag></Discovery></Domain></CycloneDDS>' "$tag"
    else
        printf '<CycloneDDS></CycloneDDS>'
    fi
}

run_case() {
    local name=$1 ddsz_tag=$2 cyclone_tag=$3 expect_match=$4
    echo "=== ${name}: ddsz tag='${ddsz_tag}' cyclone tag='${cyclone_tag}' ==="
    DDSZ_DOMAIN_TAG="$ddsz_tag" ./zig-out/bin/ddsz-tool listen "$DOMAIN" "$SECONDS_TO_RUN" \
        >/tmp/ddsz_tag.log 2>&1 &
    local ddsz_pid=$!
    sleep 1
    CYCLONEDDS_URI="$(cyclone_uri "$cyclone_tag")" /tmp/cyclone_list "$DOMAIN" \
        >/tmp/cyclone_tag.log 2>&1
    wait "$ddsz_pid" || true

    cat /tmp/cyclone_tag.log
    echo "--- ddsz view ---"
    cat /tmp/ddsz_tag.log

    local cyclone_saw_ddsz=0 ddsz_saw_cyclone=0
    if grep -q "participant key=5a5a" /tmp/cyclone_tag.log; then cyclone_saw_ddsz=1; fi
    if grep -Eq "total peers=[1-9]" /tmp/ddsz_tag.log; then ddsz_saw_cyclone=1; fi

    if [ "$expect_match" = yes ]; then
        if [ $cyclone_saw_ddsz -eq 1 ] && [ $ddsz_saw_cyclone -eq 1 ]; then
            echo "${name}: PASS"
        else
            echo "${name}: FAIL (cyclone_saw_ddsz=${cyclone_saw_ddsz} ddsz_saw_cyclone=${ddsz_saw_cyclone})"
            return 1
        fi
    else
        if [ $cyclone_saw_ddsz -eq 0 ] && [ $ddsz_saw_cyclone -eq 0 ]; then
            echo "${name}: PASS"
        else
            echo "${name}: FAIL (cyclone_saw_ddsz=${cyclone_saw_ddsz} ddsz_saw_cyclone=${ddsz_saw_cyclone})"
            return 1
        fi
    fi
    sleep 1
}

run_case "matching tags" alpha alpha yes
run_case "ddsz untagged vs tagged cyclone" "" alpha no
run_case "ddsz tagged vs untagged cyclone" alpha "" no
run_case "different tags" alpha beta no
