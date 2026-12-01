/* Oracle harness: DDS-Security adjusted participant GUID prefix
 * (CycloneDDS get_adjusted_participant_guid) for a DER certificate. */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <openssl/pem.h>
#include <openssl/x509.h>
#include <openssl/sha.h>

static void hexdump(const char *label, const unsigned char *p, size_t n) {
  printf("%s =", label);
  for (size_t i = 0; i < n; i++) printf(" %02x", p[i]);
  printf("\n");
}

int main(int argc, char **argv) {
  setvbuf(stdout, NULL, _IONBF, 0);
  const char *path = argc > 1 ? argv[1] : "src/dds/testdata/test_rsa_leaf.der";
  FILE *f = fopen(path, "rb");
  if (!f) { printf("open_failed\n"); return 1; }
  X509 *cert = d2i_X509_fp(f, NULL);
  fclose(f);
  if (!cert) { printf("parse_failed\n"); return 1; }

  unsigned char *subject = NULL;
  int sz = i2d_X509_NAME(X509_get_subject_name(cert), &subject);
  if (sz <= 0) { printf("subject_der_failed\n"); return 1; }

  unsigned char candidate[12];
  for (int i = 0; i < 12; i++) candidate[i] = (unsigned char)(0x10 + i);
  hexdump("candidate", candidate, 12);

  unsigned char high[SHA256_DIGEST_LENGTH], low[SHA256_DIGEST_LENGTH];
  SHA256(subject, (size_t)sz, high);
  SHA256(candidate, sizeof candidate, low);

  unsigned char adjusted[12];
  unsigned char hb = 0x80;
  for (int i = 0; i < 6; i++) {
    adjusted[i] = hb | (unsigned char)(high[i] >> 1);
    hb = (unsigned char)(high[i] << 7);
  }
  for (int i = 0; i < 6; i++) adjusted[i + 6] = low[i];
  hexdump("adjusted_prefix", adjusted, 12);
  OPENSSL_free(subject);
  X509_free(cert);
  return 0;
}
