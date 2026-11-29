// C helpers for the Moonlight/Sunshine pairing handshake, built on mbedTLS (shared with
// moonlight-common-c). Kept in C so they can be unit-tested off-device (tests/ios_native_tests.c).
#ifndef ORION_CRYPTO_H
#define ORION_CRYPTO_H
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// RSA-2048 key + self-signed X.509 (SHA-256) client identity.
// certDer/keyDer receive DER bytes (key is PKCS#1 RSAPrivateKey, usable by SecKeyCreateWithData).
// Returns 0 on success.
int oc_generate_identity(uint8_t* certDer, size_t certCap, size_t* certLen,
                         uint8_t* keyDer, size_t keyCap, size_t* keyLen);

// PEM (as sent by Sunshine in <plaincert>, hex-decoded) -> DER. Returns 0 on success.
int oc_pem_to_der(const char* pem, size_t pemLen, uint8_t* der, size_t cap, size_t* derLen);

// Signature value (BIT STRING contents) of an X.509 certificate.
int oc_cert_signature(const uint8_t* certDer, size_t certLen, uint8_t* sig, size_t cap, size_t* sigLen);

// RSA PKCS#1 v1.5 + SHA-256.
int oc_sign_sha256(const uint8_t* keyDer, size_t keyLen, const uint8_t* data, size_t len,
                   uint8_t* sig, size_t cap, size_t* sigLen);
int oc_verify_sha256(const uint8_t* certDer, size_t certLen, const uint8_t* data, size_t len,
                     const uint8_t* sig, size_t sigLen);  // 0 = valid

// AES-128-ECB without padding (len must be a multiple of 16), as used by GameStream pairing.
int oc_aes128_ecb(const uint8_t key[16], int encrypt, const uint8_t* in, size_t len, uint8_t* out);

void oc_sha256(const uint8_t* data, size_t len, uint8_t out[32]);
int oc_random(uint8_t* out, size_t len);

#ifdef __cplusplus
}
#endif
#endif
