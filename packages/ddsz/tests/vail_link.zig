const std = @import("std");
const vail = @import("vail");

test "optimized crypto links from the ddsz dependency graph" {
    const message = "ddsz release link";
    const ed = try vail.crypto.ed25519.generateKeyPairDeterministic(.{11} ** 32);
    const ed_sig = try vail.crypto.ed25519.sign(ed, message, null);
    try vail.crypto.ed25519.verify(ed_sig, message, ed.public_key);

    const p256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
    const p256_keys = try p256.KeyPair.generateDeterministic(.{19} ** p256.KeyPair.seed_length);
    const p256_sig = try p256_keys.sign(message, null);
    try vail.crypto.p256.verify(std.crypto.hash.sha2.Sha256, message, p256_sig, p256_keys.public_key);
}
