#!/usr/bin/env bash
# Regenerate the DDS-Security CRL test fixtures in src/dds/testdata.
#
# Produces a CA (keyUsage keyCertSign,cRLSign), three RSA-2048 leaves and two
# CRLs: test_crl.der revokes test_crl_revoked.der, test_crl_expired.der has a
# one-day validity window. The tests validate against a fixed wall clock
# (2027-01-15), so the certificate and CRL validity windows must cover it.
set -euo pipefail
cd "$(dirname "$0")/../.."

OUT=src/dds/testdata
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
mkdir -p newcerts
cat > openssl.cnf <<'EOF'
[ ca ]
default_ca = CA_default
[ CA_default ]
dir = .
database = $dir/index.txt
new_certs_dir = $dir/newcerts
certificate = $dir/ca.crt
private_key = $dir/ca.key
serial = $dir/serial
crlnumber = $dir/crlnumber
default_md = sha256
policy = policy_any
default_days = 3650
default_crl_days = 3650
x509_extensions = usr_cert
copy_extensions = none
unique_subject = no
[ policy_any ]
commonName = optional
organizationName = optional
[ usr_cert ]
basicConstraints = CA:FALSE
keyUsage = critical,digitalSignature
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid,issuer
[ crl_ext ]
authorityKeyIdentifier = keyid:always
EOF
touch index.txt && echo 1000 > serial && echo 1000 > crlnumber

openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out ca.key 2>/dev/null
openssl req -x509 -new -key ca.key -sha256 -days 3650 -subj "/CN=ddsz CRL Test CA/O=ddsz" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -out ca.crt 2>/dev/null

for name in leaf leaf2 revoked; do
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$name.key" 2>/dev/null
    openssl req -new -key "$name.key" -subj "/CN=ddsz CRL $name/O=ddsz" -out "$name.csr" 2>/dev/null
    openssl ca -batch -config openssl.cnf -in "$name.csr" -out "$name.crt" 2>/dev/null
    openssl pkcs8 -topk8 -nocrypt -in "$name.key" -outform DER -out "$name.key.der"
done

openssl ca -batch -config openssl.cnf -revoke revoked.crt 2>/dev/null
openssl ca -batch -config openssl.cnf -gencrl -out crl.pem 2>/dev/null
openssl ca -batch -config openssl.cnf -gencrl -crldays 1 -out crl_expired.pem 2>/dev/null

openssl x509 -in ca.crt -outform DER -out ca.der
for name in leaf leaf2 revoked; do
    openssl x509 -in "$name.crt" -outform DER -out "$name.der"
done
openssl crl -in crl.pem -outform DER -out crl.der
openssl crl -in crl_expired.pem -outform DER -out crl_expired.der

# OCSP responses (full OCSPResponse wrappers) for the valid and revoked leaf.
openssl ocsp -issuer ca.crt -cert leaf.crt -no_nonce -reqout req_leaf.der 2>/dev/null
openssl ocsp -index index.txt -CA ca.crt -rsigner ca.crt -rkey ca.key \
    -reqin req_leaf.der -respout resp_leaf.der -ndays 3650 2>/dev/null
openssl ocsp -issuer ca.crt -cert revoked.crt -no_nonce -reqout req_revoked.der 2>/dev/null
openssl ocsp -index index.txt -CA ca.crt -rsigner ca.crt -rkey ca.key \
    -reqin req_revoked.der -respout resp_revoked.der -ndays 3650 2>/dev/null

cp ca.der "$OUT/test_crl_ca.der"
cp crl.der "$OUT/test_crl.der"
cp crl_expired.der "$OUT/test_crl_expired.der"
cp leaf.der "$OUT/test_crl_leaf.der"
cp leaf.key.der "$OUT/test_crl_leaf.key.der"
cp leaf2.der "$OUT/test_crl_leaf2.der"
cp leaf2.key.der "$OUT/test_crl_leaf2.key.der"
cp revoked.der "$OUT/test_crl_revoked.der"
cp revoked.key.der "$OUT/test_crl_revoked.key.der"
cp resp_leaf.der "$OUT/test_ocsp_good.der"
cp resp_revoked.der "$OUT/test_ocsp_revoked.der"
chmod 600 "$OUT"/test_crl_*.key.der
echo "wrote CRL fixtures to $OUT"
