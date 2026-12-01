#!/usr/bin/env bash
# Verify that ddsz and FastDDS interpret the same FastDDS XML participant
# profile the same way. Both peers load tools/interop/profile/fastdds_profile.xml:
# ddsz through dds.qos_profiles + applyParticipantProfile, FastDDS through
# load_XML_profiles_file + create_participant_with_profile. The profile selects
# a UDPv4 user transport with the builtin transports disabled.
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-6}
XML=tools/interop/profile/fastdds_profile.xml
PROFILE=ddsz_profile_interop
DDSZ=./zig-out/bin/ddsz-profile-peer

if [ "${DDSZ_SKIP_BUILD:-0}" != 1 ]; then
    zig build -Doptimize=ReleaseFast >/dev/null
fi
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_profile_peer.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_profile_peer

fail() {
    echo "$1: FAIL"
    exit 1
}

echo "== ddsz profile publisher -> FastDDS profile subscriber =="
/tmp/fastdds_profile_peer sub "$DOMAIN" $((SECONDS_TO_RUN + 3)) "$XML" "$PROFILE" >/tmp/fastdds_profile_sub.log 2>&1 &
pid=$!
sleep 2
timeout $((SECONDS_TO_RUN + 5)) "$DDSZ" pub "$DOMAIN" "$SECONDS_TO_RUN" "$XML" "$PROFILE" >/tmp/ddsz_profile_pub.log 2>&1 || true
wait $pid || true
tail -2 /tmp/fastdds_profile_sub.log
grep -q "FASTDDS_PROFILE_SUB received=[1-9]" /tmp/fastdds_profile_sub.log || {
    cat /tmp/ddsz_profile_pub.log
    fail "FastDDS profile subscriber"
}
grep -q "wrong=0" /tmp/fastdds_profile_sub.log || fail "FastDDS profile subscriber payload"
echo "ddsz profile publisher -> FastDDS profile subscriber: PASS"

echo "== FastDDS profile publisher -> ddsz profile subscriber =="
timeout $((SECONDS_TO_RUN + 5)) "$DDSZ" sub "$((DOMAIN + 1))" $((SECONDS_TO_RUN + 3)) "$XML" "$PROFILE" >/tmp/ddsz_profile_sub.log 2>&1 &
pid=$!
sleep 2
/tmp/fastdds_profile_peer pub "$((DOMAIN + 1))" "$SECONDS_TO_RUN" "$XML" "$PROFILE" >/tmp/fastdds_profile_pub.log 2>&1 || true
wait $pid || true
tail -2 /tmp/ddsz_profile_sub.log
grep -q "PROFILE_SUB received=[1-9]" /tmp/ddsz_profile_sub.log || {
    cat /tmp/fastdds_profile_pub.log
    fail "ddsz profile subscriber"
}
grep -q "wrong=0" /tmp/ddsz_profile_sub.log || fail "ddsz profile subscriber payload"
echo "FastDDS profile publisher -> ddsz profile subscriber: PASS"

echo "Participant profile interop: PASS"
