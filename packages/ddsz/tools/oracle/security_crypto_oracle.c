/* Oracle harness: drives Cyclone DDS 0.10.5 builtin cryptographic plugin
 * primitives (key derivation + AES-GCM) to produce byte-exact test vectors
 * for ddsz's Zig implementation. */
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <stddef.h>

typedef struct { unsigned char data[32]; } crypto_session_key_t;
typedef struct { unsigned char data[16]; } crypto_hmac_t;
struct init_vector { unsigned char u[12]; };
typedef struct { const unsigned char *base; size_t length; } const_tainted_crypto_data_t;
typedef struct { unsigned char *base; size_t length; } tainted_crypto_data_t;
typedef struct { tainted_crypto_data_t x; } trusted_crypto_data_t;
typedef struct {
  uint32_t key_size;
  uint32_t id;
  crypto_session_key_t key;
} remote_session_info;
typedef struct {
  char *message;
  int32_t code;
  int32_t minor_code;
} security_exception;

extern bool crypto_calculate_session_key(crypto_session_key_t *session_key,
                                         uint32_t session_id,
                                         const unsigned char *master_salt,
                                         const unsigned char *master_key,
                                         int transformation_kind, void *ex);
extern bool crypto_calculate_receiver_specific_key(crypto_session_key_t *session_key,
                                                   uint32_t session_id,
                                                   const unsigned char *master_salt,
                                                   const unsigned char *master_key,
                                                   int transformation_kind, void *ex);
extern bool crypto_cipher_encrypt_data(const crypto_session_key_t *session_key,
                                       uint32_t key_size,
                                       const struct init_vector *iv,
                                       size_t num_inp,
                                       const trusted_crypto_data_t *inpdata,
                                       trusted_crypto_data_t *outpdata,
                                       crypto_hmac_t *tag, void *ex);
extern bool crypto_cipher_decrypt_data(const remote_session_info *session,
                                       const struct init_vector *iv,
                                       size_t num_inp,
                                       const const_tainted_crypto_data_t *inpdata,
                                       tainted_crypto_data_t *outpdata,
                                       crypto_hmac_t *tag, void *ex);

static void hexdump(const char *label, const unsigned char *p, size_t n) {
  printf("%s =", label);
  for (size_t i = 0; i < n; i++) printf(" %02x", p[i]);
  printf("\n");
}

static void make_iv(struct init_vector *iv, uint32_t session_id, uint64_t suffix) {
  iv->u[0] = (unsigned char)(session_id >> 24);
  iv->u[1] = (unsigned char)(session_id >> 16);
  iv->u[2] = (unsigned char)(session_id >> 8);
  iv->u[3] = (unsigned char)(session_id);
  for (int i = 0; i < 8; i++) iv->u[4 + i] = (unsigned char)(suffix >> (56 - 8 * i));
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  security_exception ex = { NULL, 0, 0 };
  unsigned char master_key[32], master_salt[32];
  for (int i = 0; i < 32; i++) { master_key[i] = (unsigned char)i; master_salt[i] = (unsigned char)(0x20 + i); }
  const uint32_t session_id = 0x11223344u;
  const uint64_t suffix = 0x0102030405060708ull;
  unsigned char plain[32];
  for (int i = 0; i < 32; i++) plain[i] = (unsigned char)(0xa0 + i);
  struct init_vector iv;

  printf("# master_key = 00..1f, master_salt = 20..3f, session_id = 11223344\n");
  printf("# plaintext = a0..bf\n");

  crypto_session_key_t k;
  for (int kind = 2; kind <= 4; kind += 2) { /* AES128_GCM, AES256_GCM */
    uint32_t kb = (kind == 2) ? 16 : 32;
    if (!crypto_calculate_session_key(&k, session_id, master_salt, master_key, kind, &ex)) return 1;
    char lbl[64]; snprintf(lbl, sizeof lbl, "session_key_%u", kb * 8);
    hexdump(lbl, k.data, kb);
    if (!crypto_calculate_receiver_specific_key(&k, session_id, master_salt, master_key, kind, &ex)) return 1;
    snprintf(lbl, sizeof lbl, "receiver_key_%u", kb * 8);
    hexdump(lbl, k.data, kb);
  }

  /* AES128-GCM encrypt */
  crypto_session_key_t key128, key256;
  crypto_calculate_session_key(&key128, session_id, master_salt, master_key, 2, &ex);
  crypto_calculate_session_key(&key256, session_id, master_salt, master_key, 4, &ex);
  make_iv(&iv, session_id, suffix);

  {
    unsigned char ct[32]; crypto_hmac_t tag;
    trusted_crypto_data_t in = {{ plain, sizeof plain }};
    trusted_crypto_data_t out = {{ ct, sizeof ct }};
    if (!crypto_cipher_encrypt_data(&key128, 128, &iv, 1, &in, &out, &tag, &ex)) return 1;
    hexdump("gcm128_ct", ct, 32); hexdump("gcm128_tag", tag.data, 16);
    remote_session_info rs = { .key_size = 128, .id = session_id, .key = key128 };
    unsigned char pt[32]; const_tainted_crypto_data_t cin = { ct, sizeof ct };
    tainted_crypto_data_t pout = { pt, sizeof pt };
    if (!crypto_cipher_decrypt_data(&rs, &iv, 1, &cin, &pout, &tag, &ex)) return 1;
    printf("gcm128_decrypt_ok = %d\n", memcmp(pt, plain, 32) == 0);
    ct[0] ^= 1;
    printf("gcm128_tamper_rejected = %d\n", !crypto_cipher_decrypt_data(&rs, &iv, 1, &cin, &pout, &tag, &ex));
  }
  {
    unsigned char ct[32]; crypto_hmac_t tag;
    trusted_crypto_data_t in = {{ plain, sizeof plain }};
    trusted_crypto_data_t out = {{ ct, sizeof ct }};
    if (!crypto_cipher_encrypt_data(&key256, 256, &iv, 1, &in, &out, &tag, &ex)) return 1;
    hexdump("gcm256_ct", ct, 32); hexdump("gcm256_tag", tag.data, 16);
  }
  {
    crypto_hmac_t tag;
    trusted_crypto_data_t in = {{ plain, sizeof plain }};
    if (!crypto_cipher_encrypt_data(&key128, 128, &iv, 1, &in, NULL, &tag, &ex)) return 1;
    hexdump("gmac128_tag", tag.data, 16);
  }
  {
    crypto_hmac_t tag;
    trusted_crypto_data_t in = {{ plain, sizeof plain }};
    if (!crypto_cipher_encrypt_data(&key256, 256, &iv, 1, &in, NULL, &tag, &ex)) return 1;
    hexdump("gmac256_tag", tag.data, 16);
  }
  {
    /* Receiver-specific MAC: GMAC over a 16-byte common_mac value. */
    crypto_session_key_t rk;
    crypto_calculate_receiver_specific_key(&rk, session_id, master_salt, master_key, 2, &ex);
    unsigned char common[16];
    for (int i = 0; i < 16; i++) common[i] = (unsigned char)(0x30 + i);
    crypto_hmac_t tag;
    trusted_crypto_data_t in = {{ common, sizeof common }};
    if (!crypto_cipher_encrypt_data(&rk, 128, &iv, 1, &in, NULL, &tag, &ex)) return 1;
    hexdump("receiver_mac128", tag.data, 16);
  }
  return 0;
}
