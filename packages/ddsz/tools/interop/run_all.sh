#!/usr/bin/env bash
# Run every interoperability script with its documented arguments and report a
# single pass/fail summary. Benchmarks are excluded; run them separately with
# run_fastdds_bench.sh and run_discovery_bench.sh.
set -uo pipefail
cd "$(dirname "$0")/../.."

DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-5}
TIMEOUT=${TIMEOUT:-300}
failures=0
total=0

run_script() {
    local script=$1
    shift
    total=$((total + 1))
    echo "=== $script $*"
    if timeout "$TIMEOUT" "$script" "$@" >/tmp/ddsz_interop_all.log 2>&1; then
        echo "PASS $script"
    else
        echo "FAIL $script"
        tail -20 /tmp/ddsz_interop_all.log
        failures=$((failures + 1))
    fi
}

for script in tools/interop/run_*_interop.sh; do
    case "$script" in
        # This script takes a profile name, not domain/seconds.
        *run_fastdds_qos_profile_interop.sh) run_script "$script" ;;
        *) run_script "$script" "$DOMAIN" "$SECONDS_TO_RUN" ;;
    esac
done

echo "Interop matrix: $((total - failures))/$total passed"
if [ "$failures" -ne 0 ]; then
    echo "Interop matrix: FAIL ($failures script(s))"
    exit 1
fi
echo "Interop matrix: PASS"
