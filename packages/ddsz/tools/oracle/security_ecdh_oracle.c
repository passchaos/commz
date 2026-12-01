/* Oracle harness: DDS-Security ECDH prime256v1 public-key octet format and
 * shared-secret derivation, cross-checked against Cyclone DDS 0.10.5's
 * dh_public_key_to_oct/dh_oct_to_public_key and OpenSSL EVP_PKEY_derive. */
#include <stdio.h>
#include <string.h>
#include <stdint.h>
#include <openssl/ec.h>
#include <openssl/evp.h>
#include <openssl/bn.h>
#include <openssl/obj_mac.h>
#include <openssl/sha.h>

typedef enum {
  AUTH_ALGO_KIND_UNKNOWN,
  AUTH_ALGO_KIND_RSA_2048,
  AUTH_ALGO_KIND_EC_PRIME256V1
} AuthenticationAlgoKind_t;

extern int dh_public_key_to_oct(EVP_PKEY *pkey, AuthenticationAlgoKind_t algo,
                                unsigned char **buffer, uint32_t *length, void *ex);
extern int dh_oct_to_public_key(EVP_PKEY **pkey, AuthenticationAlgoKind_t algo,
                                const unsigned char *keystr, uint32_t size, void *ex);

static void hexdump(const char *label, const unsigned char *p, size_t n) {
  printf("%s =", label);
  for (size_t i = 0; i < n; i++) printf(" %02x", p[i]);
  printf("\n");
}

static EVP_PKEY *key_from_scalar(const unsigned char scalar[32]) {
  EC_KEY *ec = EC_KEY_new_by_curve_name(NID_X9_62_prime256v1);
  if (!ec) return NULL;
  BIGNUM *priv = BN_bin2bn(scalar, 32, NULL);
  const EC_GROUP *group = EC_KEY_get0_group(ec);
  EC_POINT *pub = EC_POINT_new(group);
  BN_CTX *ctx = BN_CTX_new();
  if (!priv || !pub || !ctx ||
      !EC_POINT_mul(group, pub, priv, NULL, NULL, ctx) ||
      !EC_KEY_set_private_key(ec, priv) ||
      !EC_KEY_set_public_key(ec, pub)) {
    BN_free(priv); EC_POINT_free(pub); BN_CTX_free(ctx); EC_KEY_free(ec);
    return NULL;
  }
  EVP_PKEY *pkey = EVP_PKEY_new();
  EVP_PKEY_set1_EC_KEY(pkey, ec);
  BN_free(priv); EC_POINT_free(pub); BN_CTX_free(ctx); EC_KEY_free(ec);
  return pkey;
}

static int derive(EVP_PKEY *priv, EVP_PKEY *peer, unsigned char out[32]) {
  EVP_PKEY_CTX *ctx = EVP_PKEY_CTX_new(priv, NULL);
  size_t len = 32;
  if (!ctx || EVP_PKEY_derive_init(ctx) <= 0 ||
      EVP_PKEY_derive_set_peer(ctx, peer) <= 0 ||
      EVP_PKEY_derive(ctx, out, &len) <= 0) {
    EVP_PKEY_CTX_free(ctx);
    return 0;
  }
  EVP_PKEY_CTX_free(ctx);
  return len == 32;
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  unsigned char a[32], b[32];
  SHA256((const unsigned char *)"ddsz-ecdh-a", 11, a);
  SHA256((const unsigned char *)"ddsz-ecdh-b", 11, b);
  /* Ensure the scalars are canonical and non-zero for P-256. */
  a[0] &= 0x7f; b[0] &= 0x7f;
  hexdump("secret_a", a, 32);
  hexdump("secret_b", b, 32);

  EVP_PKEY *ka = key_from_scalar(a);
  EVP_PKEY *kb = key_from_scalar(b);
  if (!ka || !kb) { printf("keygen_failed\n"); return 1; }

  unsigned char *oct_a = NULL, *oct_b = NULL;
  uint32_t len_a = 0, len_b = 0;
  if (dh_public_key_to_oct(ka, AUTH_ALGO_KIND_EC_PRIME256V1, &oct_a, &len_a, NULL) != 0 ||
      dh_public_key_to_oct(kb, AUTH_ALGO_KIND_EC_PRIME256V1, &oct_b, &len_b, NULL) != 0) {
    printf("cyclone_export_failed\n");
    return 1;
  }
  hexdump("public_a", oct_a, len_a);
  hexdump("public_b", oct_b, len_b);

  unsigned char shared[32];
  if (!derive(ka, kb, shared)) { printf("derive_failed\n"); return 1; }
  hexdump("shared_x", shared, 32);
  unsigned char shared_hash[32];
  SHA256(shared, 32, shared_hash);
  hexdump("shared_secret", shared_hash, 32);

  /* Round-trip the public key through Cyclone's importer/exporter. */
  EVP_PKEY *imported = NULL;
  if (dh_oct_to_public_key(&imported, AUTH_ALGO_KIND_EC_PRIME256V1, oct_b, len_b, NULL) != 0) {
    printf("cyclone_import_failed\n");
    return 1;
  }
  unsigned char *oct_b2 = NULL;
  uint32_t len_b2 = 0;
  if (dh_public_key_to_oct(imported, AUTH_ALGO_KIND_EC_PRIME256V1, &oct_b2, &len_b2, NULL) != 0) {
    printf("cyclone_reexport_failed\n");
    return 1;
  }
  printf("roundtrip_equal = %d\n", len_b2 == len_b && memcmp(oct_b, oct_b2, len_b) == 0);
  return 0;
}
