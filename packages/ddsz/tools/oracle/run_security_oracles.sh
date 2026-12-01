#!/usr/bin/env bash
# Regenerate the DDS-Security oracle vectors embedded in
# src/dds/security.zig and src/dds/security_exchange.zig.
#
# The vectors are produced by the CycloneDDS 0.10.5 libraries shipped with
# ROS 2 Humble: libdds_security_crypto.so (key derivation, AES-GCM) and
# libddsc.so (generic participant message / key-material serializers).
set -euo pipefail
cd "$(dirname "$0")/../.."

PREFIX=${CYCLONE_PREFIX:-/opt/ros/humble}
CC=${CC:-cc}

echo "== crypto primitives (libdds_security_crypto) =="
$CC -O2 -o /tmp/ddsz_security_crypto_oracle tools/oracle/security_crypto_oracle.c \
    -L"$PREFIX/lib" -ldds_security_crypto -lcrypto -Wl,-rpath,"$PREFIX/lib"
/tmp/ddsz_security_crypto_oracle

echo
echo "== handshake / key-exchange wire format (libddsc) =="
$CC -O2 -o /tmp/ddsz_security_exchange_oracle tools/oracle/security_exchange_oracle.c \
    -I"$PREFIX/include" -L"$PREFIX/lib" -lddsc -Wl,-rpath,"$PREFIX/lib"
/tmp/ddsz_security_exchange_oracle

echo
echo "== SPDP participant identity parameter list (libddsc) =="
$CC -O2 -o /tmp/ddsz_security_participant_data_oracle tools/oracle/security_participant_data_oracle.c \
    -I"$PREFIX/include" -L"$PREFIX/lib" -lddsc -Wl,-rpath,"$PREFIX/lib"
/tmp/ddsz_security_participant_data_oracle

echo
echo "== handshake hash/signature content (libddsc) =="
$CC -O2 -o /tmp/ddsz_security_handshake_oracle tools/oracle/security_handshake_oracle.c \
    -I"$PREFIX/include" -L"$PREFIX/lib" -lddsc -lcrypto -Wl,-rpath,"$PREFIX/lib"
/tmp/ddsz_security_handshake_oracle

echo
echo "== ECDH prime256v1 public key format and shared secret =="
$CC -O2 -w -o /tmp/ddsz_security_ecdh_oracle tools/oracle/security_ecdh_oracle.c \
    -L"$PREFIX/lib" -ldds_security_auth -lcrypto -Wl,-rpath,"$PREFIX/lib"
/tmp/ddsz_security_ecdh_oracle

echo
echo "== adjusted participant GUID prefix (CycloneDDS) =="
$CC -O2 -o /tmp/ddsz_security_guid_oracle tools/oracle/security_guid_oracle.c -lcrypto
/tmp/ddsz_security_guid_oracle src/dds/testdata/test_rsa_leaf.der

echo
echo "== key-exchange material derivation (DDS-Security tables 67/68) =="
$CC -O2 -o /tmp/ddsz_security_keyexchange_oracle tools/oracle/security_keyexchange_oracle.c -lcrypto
/tmp/ddsz_security_keyexchange_oracle

echo
echo "== OpenSSL RSA-PSS signature over the reply payload =="
openssl dgst -sha256 -sign tools/oracle/test_rsa_2048.pem \
    -sigopt rsa_padding_mode:pss -sigopt rsa_pss_saltlen:digest \
    -out /tmp/ddsz_test_rsa_2048_reply.sig /tmp/ddsz_reply_payload.bin
openssl dgst -sha256 -verify <(openssl pkey -in tools/oracle/test_rsa_2048.pem -pubout) \
    -sigopt rsa_padding_mode:pss -sigopt rsa_pss_saltlen:digest \
    -signature /tmp/ddsz_test_rsa_2048_reply.sig /tmp/ddsz_reply_payload.bin
