/* Oracle harness: DDS-Security key-exchange material derivation
 * (DDS-Security 1.1 tables 67/68, matching CycloneDDS calculate_kx_keys). */
#include <stdio.h>
#include <string.h>
#include <openssl/sha.h>
#include <openssl/hmac.h>

static void hexdump(const char *label, const unsigned char *p, size_t n) {
  printf("%s =", label);
  for (size_t i = 0; i < n; i++) printf(" %02x", p[i]);
  printf("\n");
}

int main(void) {
  setvbuf(stdout, NULL, _IONBF, 0);
  unsigned char shared[32], challenge1[32], challenge2[32];
  for (int i = 0; i < 32; i++) {
    shared[i] = (unsigned char)(0x80 + i);
    challenge1[i] = (unsigned char)(0x40 + i);
    challenge2[i] = (unsigned char)(0x20 + i);
  }
  static const char salt_cookie[] = "keyexchange salt";
  static const char key_cookie[] = "key exchange key";

  unsigned char salt_input[32 + sizeof(salt_cookie) - 1 + 32];
  memcpy(salt_input, challenge1, 32);
  memcpy(salt_input + 32, salt_cookie, sizeof(salt_cookie) - 1);
  memcpy(salt_input + 32 + sizeof(salt_cookie) - 1, challenge2, 32);
  unsigned char salt_hash[32];
  SHA256(salt_input, sizeof salt_input, salt_hash);

  unsigned char key_input[32 + sizeof(key_cookie) - 1 + 32];
  memcpy(key_input, challenge2, 32);
  memcpy(key_input + 32, key_cookie, sizeof(key_cookie) - 1);
  memcpy(key_input + 32 + sizeof(key_cookie) - 1, challenge1, 32);
  unsigned char key_hash[32];
  SHA256(key_input, sizeof key_input, key_hash);

  unsigned char master_salt[32], master_sender_key[32];
  unsigned int len = 32;
  HMAC(EVP_sha256(), salt_hash, 32, shared, 32, master_salt, &len);
  HMAC(EVP_sha256(), key_hash, 32, shared, 32, master_sender_key, &len);
  hexdump("shared_secret", shared, 32);
  hexdump("challenge1", challenge1, 32);
  hexdump("challenge2", challenge2, 32);
  hexdump("master_salt", master_salt, 32);
  hexdump("master_sender_key", master_sender_key, 32);
  return 0;
}
