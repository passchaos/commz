#!/usr/bin/env bash
# Verify TLS 1.3 protected RTPS over TCP interoperability with FastDDS 2.6.11.
#
# FastDDS uses its TCP transport with apply_security=true and OpenSSL PEM
# files; ddsz reads the same X.509 material as DER. SPDP is bootstrapped over
# UDP multicast, while SEDP and user data run over mutual-TLS TCP using the
# RTCP dialect (DDSZ_TCP_DIALECT=fastdds).
set -euo pipefail
cd "$(dirname "$0")/../.."

CXX=${CXX:-g++}
FASTDDS_PREFIX=${FASTDDS_PREFIX:-/opt/ros/humble}
DOMAIN=${1:-0}
SECONDS_TO_RUN=${2:-8}
FASTDDS_TCP_PORT=${FASTDDS_TCP_PORT:-5100}
DDSZ_TCP_PORT=${DDSZ_TCP_PORT:-60000}
RELIABLE=${RELIABLE:-0}

zig build >/dev/null
$CXX -O2 -std=c++17 -I"$FASTDDS_PREFIX/include" tools/interop/fastdds_interop.cpp \
    -L"$FASTDDS_PREFIX/lib" -lfastrtps -lfastcdr -Wl,-rpath,"$FASTDDS_PREFIX/lib" \
    -o /tmp/fastdds_tls_interop

# FastDDS/OpenSSL consume PEM; ddsz consumes the original DER files.
openssl x509 -inform DER -in src/dds/testdata/test_rsa_leaf.der -out /tmp/ddsz_tls_leaf.pem
openssl pkey -inform DER -in src/dds/testdata/test_rsa_leaf.key.der -out /tmp/ddsz_tls_leaf.key.pem
openssl x509 -inform DER -in src/dds/testdata/test_ca.der -out /tmp/ddsz_tls_ca.pem

export FASTDDS_TLS_CA=/tmp/ddsz_tls_ca.pem
export FASTDDS_TLS_CERT=/tmp/ddsz_tls_leaf.pem
export FASTDDS_TLS_KEY=/tmp/ddsz_tls_leaf.key.pem
export FASTDDS_TCP_PORT
export DDSZ_TCP_DIALECT=fastdds
export DDSZ_TCP_PORT
export DDSZ_TLS_CERT=src/dds/testdata/test_rsa_leaf.der
export DDSZ_TLS_KEY=src/dds/testdata/test_rsa_leaf.key.der
export DDSZ_TLS_CA=src/dds/testdata/test_ca.der
if [ "$RELIABLE" = "1" ]; then
    export DDSZ_RELIABLE=1
    export FASTDDS_RELIABLE=1
fi

echo "== FastDDS TLS subscriber <- ddsz TLS publisher =="
/tmp/fastdds_tls_interop sub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_tls_sub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool publish-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_tls_pub.log 2>&1 || true
wait $FASTDDS_PID || true
grep "FASTDDS_SUB" /tmp/fastdds_tls_sub.log || true
if ! grep -q "FASTDDS_SUB received=[1-9]" /tmp/fastdds_tls_sub.log; then
    echo "FastDDS TLS subscriber interop: FAIL"
    exit 1
fi
echo "FastDDS TLS subscriber interop: PASS"

echo "== ddsz TLS subscriber <- FastDDS TLS publisher =="
/tmp/fastdds_tls_interop pub "$SECONDS_TO_RUN" "$DOMAIN" >/tmp/fastdds_tls_pub.log 2>&1 &
FASTDDS_PID=$!
sleep 2
./zig-out/bin/ddsz-tool subscribe-sample "$DOMAIN" "$((SECONDS_TO_RUN - 1))" >/tmp/ddsz_tls_sub.log 2>&1 || true
wait $FASTDDS_PID || true
tail -2 /tmp/ddsz_tls_sub.log
if ! grep -q "received=[1-9]" /tmp/ddsz_tls_sub.log; then
    echo "ddsz TLS subscriber interop: FAIL"
    exit 1
fi
echo "ddsz TLS subscriber interop: PASS"
