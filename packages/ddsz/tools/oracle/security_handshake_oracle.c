/* Oracle harness: Cyclone DDS 0.10.5 security handshake signature content.
 * Serializes the BinaryPropertyArray used for hash_c1/hash_c2 and for the
 * reply/final RSA-PSS signatures, and writes the reply payload to
 * /tmp/ddsz_reply_payload.bin for external signing. */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <openssl/sha.h>
#include <dds/features.h>
#include <dds/security/dds_security_api.h>
#include <dds/security/core/dds_security_serialize.h>

static void hexdump(const char *label, const unsigned char *p, size_t n) {
  printf("%s =", label);
  for (size_t i = 0; i < n; i++) printf(" %02x", p[i]);
  printf("\n");
}

static void write_file(const char *path, const unsigned char *p, size_t n) {
  FILE *f = fopen(path, "wb");
  if (!f) return;
  fwrite(p, 1, n, f);
  fclose(f);
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  unsigned char cid[4] = { 1, 2, 3, 4 };
  unsigned char pdata[2] = { 0xaa, 0xbb };
  DDS_Security_BinaryProperty_t base[5];
  memset(base, 0, sizeof base);
  base[0].name = "c.id";      base[0].value._length = 4; base[0].value._buffer = cid;
  base[1].name = "c.perm";    base[1].value._length = (uint32_t)strlen("permissions"); base[1].value._buffer = (unsigned char *)"permissions";
  base[2].name = "c.pdata";   base[2].value._length = 2; base[2].value._buffer = pdata;
  base[3].name = "c.dsign_algo"; base[3].value._length = (uint32_t)strlen("RSASSA-PSS-SHA256"); base[3].value._buffer = (unsigned char *)"RSASSA-PSS-SHA256";
  base[4].name = "c.kagree_algo"; base[4].value._length = (uint32_t)strlen("ECDH+prime256v1-CEUM"); base[4].value._buffer = (unsigned char *)"ECDH+prime256v1-CEUM";
  const DDS_Security_BinaryProperty_t *base_ptrs[5] = { &base[0], &base[1], &base[2], &base[3], &base[4] };

  DDS_Security_Serializer ser = DDS_Security_Serializer_new(4096, 4096);
  DDS_Security_Serialize_BinaryPropertyArray(ser, base_ptrs, 5);
  unsigned char *buf = NULL;
  size_t len = 0;
  DDS_Security_Serializer_buffer(ser, &buf, &len);
  hexdump("base_props", buf, len);
  unsigned char hash_c1[SHA256_DIGEST_LENGTH];
  SHA256(buf, len, hash_c1);
  hexdump("hash_c1", hash_c1, sizeof hash_c1);
  DDS_Security_Serializer_free(ser);

  unsigned char hash_c2[32], challenge2[32], dh2[4] = { 0x30, 0x31, 0x32, 0x33 };
  unsigned char challenge1[32], dh1[4] = { 0x50, 0x51, 0x52, 0x53 }, hash_c1_val[32];
  for (int i = 0; i < 32; i++) {
    hash_c2[i] = (unsigned char)(0x10 + i);
    challenge2[i] = (unsigned char)(0x20 + i);
    challenge1[i] = (unsigned char)(0x40 + i);
    hash_c1_val[i] = (unsigned char)(0x60 + i);
  }

  DDS_Security_BinaryProperty_t sig_props[6];
  memset(sig_props, 0, sizeof sig_props);
  sig_props[0].name = "hash_c2";    sig_props[0].value._length = 32; sig_props[0].value._buffer = hash_c2;
  sig_props[1].name = "challenge2"; sig_props[1].value._length = 32; sig_props[1].value._buffer = challenge2;
  sig_props[2].name = "dh2";        sig_props[2].value._length = 4;  sig_props[2].value._buffer = dh2;
  sig_props[3].name = "challenge1"; sig_props[3].value._length = 32; sig_props[3].value._buffer = challenge1;
  sig_props[4].name = "dh1";        sig_props[4].value._length = 4;  sig_props[4].value._buffer = dh1;
  sig_props[5].name = "hash_c1";    sig_props[5].value._length = 32; sig_props[5].value._buffer = hash_c1_val;
  const DDS_Security_BinaryProperty_t *sig_ptrs[6] = { &sig_props[0], &sig_props[1], &sig_props[2], &sig_props[3], &sig_props[4], &sig_props[5] };

  ser = DDS_Security_Serializer_new(4096, 4096);
  DDS_Security_Serialize_BinaryPropertyArray(ser, sig_ptrs, 6);
  DDS_Security_Serializer_buffer(ser, &buf, &len);
  hexdump("reply_signature_payload", buf, len);
  write_file("/tmp/ddsz_reply_payload.bin", buf, len);
  DDS_Security_Serializer_free(ser);
  return 0;
}
