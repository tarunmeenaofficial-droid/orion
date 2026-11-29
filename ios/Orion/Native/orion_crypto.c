#include "orion_crypto.h"

#include <mbedtls/aes.h>
#include <mbedtls/ctr_drbg.h>
#include <mbedtls/entropy.h>
#include <mbedtls/pem.h>
#include <mbedtls/pk.h>
#include <mbedtls/rsa.h>
#include <mbedtls/sha256.h>
#include <mbedtls/x509_crt.h>
#include <psa/crypto.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static mbedtls_entropy_context g_entropy;
static mbedtls_ctr_drbg_context g_drbg;
static int g_ready = 0;

static int rng(void* ctx, unsigned char* out, size_t len) {
    (void)ctx;
    pthread_mutex_lock(&g_mu);
    int rc = MBEDTLS_ERR_CTR_DRBG_ENTROPY_SOURCE_FAILED;
    if (!g_ready) {
        psa_crypto_init();
        mbedtls_entropy_init(&g_entropy);
        mbedtls_ctr_drbg_init(&g_drbg);
        const char* pers = "orion-ios";
        if (mbedtls_ctr_drbg_seed(&g_drbg, mbedtls_entropy_func, &g_entropy, (const unsigned char*)pers, strlen(pers)) == 0)
            g_ready = 1;
    }
    if (g_ready) {
        rc = 0;
        while (len && rc == 0) {
            size_t n = len > MBEDTLS_CTR_DRBG_MAX_REQUEST ? MBEDTLS_CTR_DRBG_MAX_REQUEST : len;
            rc = mbedtls_ctr_drbg_random(&g_drbg, out, n);
            out += n;
            len -= n;
        }
    }
    pthread_mutex_unlock(&g_mu);
    return rc;
}

int oc_random(uint8_t* out, size_t len) { return rng(NULL, out, len); }

void oc_sha256(const uint8_t* data, size_t len, uint8_t out[32]) { mbedtls_sha256(data, len, out, 0); }

int oc_generate_identity(uint8_t* certDer, size_t certCap, size_t* certLen, uint8_t* keyDer, size_t keyCap, size_t* keyLen) {
    mbedtls_pk_context key;
    mbedtls_x509write_cert crt;
    mbedtls_pk_init(&key);
    mbedtls_x509write_crt_init(&crt);
    int rc = -1;
    unsigned char serial[16];
    unsigned char buf[8192];
    do {
        if (mbedtls_pk_setup(&key, mbedtls_pk_info_from_type(MBEDTLS_PK_RSA))) break;
        if (mbedtls_rsa_gen_key(mbedtls_pk_rsa(key), rng, NULL, 2048, 65537)) break;
        if (oc_random(serial, sizeof serial)) break;
        serial[0] = (serial[0] & 0x3f) | 0x40;  // positive, no leading zero byte (strict DER)
        mbedtls_x509write_crt_set_version(&crt, MBEDTLS_X509_CRT_VERSION_3);
        mbedtls_x509write_crt_set_md_alg(&crt, MBEDTLS_MD_SHA256);
        mbedtls_x509write_crt_set_subject_key(&crt, &key);
        mbedtls_x509write_crt_set_issuer_key(&crt, &key);
        if (mbedtls_x509write_crt_set_serial_raw(&crt, serial, sizeof serial)) break;
        if (mbedtls_x509write_crt_set_subject_name(&crt, "CN=NVIDIA GameStream Client")) break;
        if (mbedtls_x509write_crt_set_issuer_name(&crt, "CN=NVIDIA GameStream Client")) break;
        if (mbedtls_x509write_crt_set_validity(&crt, "20250101000000", "20450101000000")) break;
        // A v3 certificate must carry at least one extension: mbedtls otherwise writes an empty
        // Extensions SEQUENCE, which iOS's strict certificate parser rejects (errSecDecode -26275).
        if (mbedtls_x509write_crt_set_basic_constraints(&crt, 0, -1)) break;
        int n = mbedtls_x509write_crt_der(&crt, buf, sizeof buf, rng, NULL);  // written at the END of buf
        if (n <= 0 || (size_t)n > certCap) break;
        memcpy(certDer, buf + sizeof buf - n, n);
        *certLen = (size_t)n;
        n = mbedtls_pk_write_key_der(&key, buf, sizeof buf);
        if (n <= 0 || (size_t)n > keyCap) break;
        memcpy(keyDer, buf + sizeof buf - n, n);
        *keyLen = (size_t)n;
        rc = 0;
    } while (0);
    memset(buf, 0, sizeof buf);
    mbedtls_x509write_crt_free(&crt);
    mbedtls_pk_free(&key);
    return rc;
}

int oc_pem_to_der(const char* pem, size_t pemLen, uint8_t* der, size_t cap, size_t* derLen) {
    mbedtls_x509_crt crt;
    mbedtls_x509_crt_init(&crt);
    // mbedtls requires a NUL-terminated PEM buffer.
    unsigned char* tmp = (unsigned char*)malloc(pemLen + 1);
    if (!tmp) return -1;
    memcpy(tmp, pem, pemLen);
    tmp[pemLen] = 0;
    int rc = mbedtls_x509_crt_parse(&crt, tmp, pemLen + 1);
    free(tmp);
    if (rc == 0) {
        if (crt.raw.len > cap) rc = -1;
        else {
            memcpy(der, crt.raw.p, crt.raw.len);
            *derLen = crt.raw.len;
        }
    }
    mbedtls_x509_crt_free(&crt);
    return rc;
}

int oc_cert_signature(const uint8_t* certDer, size_t certLen, uint8_t* sig, size_t cap, size_t* sigLen) {
    mbedtls_x509_crt crt;
    mbedtls_x509_crt_init(&crt);
    int rc = mbedtls_x509_crt_parse_der(&crt, certDer, certLen);
    if (rc == 0) {
        if (crt.MBEDTLS_PRIVATE(sig).len > cap) rc = -1;
        else {
            memcpy(sig, crt.MBEDTLS_PRIVATE(sig).p, crt.MBEDTLS_PRIVATE(sig).len);
            *sigLen = crt.MBEDTLS_PRIVATE(sig).len;
        }
    }
    mbedtls_x509_crt_free(&crt);
    return rc;
}

int oc_sign_sha256(const uint8_t* keyDer, size_t keyLen, const uint8_t* data, size_t len, uint8_t* sig, size_t cap, size_t* sigLen) {
    mbedtls_pk_context key;
    mbedtls_pk_init(&key);
    uint8_t hash[32];
    oc_sha256(data, len, hash);
    int rc = mbedtls_pk_parse_key(&key, keyDer, keyLen, NULL, 0, rng, NULL);
    if (rc == 0) rc = mbedtls_pk_sign(&key, MBEDTLS_MD_SHA256, hash, sizeof hash, sig, cap, sigLen, rng, NULL);
    mbedtls_pk_free(&key);
    return rc;
}

int oc_verify_sha256(const uint8_t* certDer, size_t certLen, const uint8_t* data, size_t len, const uint8_t* sig, size_t sigLen) {
    mbedtls_x509_crt crt;
    mbedtls_x509_crt_init(&crt);
    uint8_t hash[32];
    oc_sha256(data, len, hash);
    int rc = mbedtls_x509_crt_parse_der(&crt, certDer, certLen);
    if (rc == 0) rc = mbedtls_pk_verify(&crt.pk, MBEDTLS_MD_SHA256, hash, sizeof hash, sig, sigLen);
    mbedtls_x509_crt_free(&crt);
    return rc;
}

int oc_aes128_ecb(const uint8_t key[16], int encrypt, const uint8_t* in, size_t len, uint8_t* out) {
    if (len % 16) return -1;
    mbedtls_aes_context aes;
    mbedtls_aes_init(&aes);
    int rc = encrypt ? mbedtls_aes_setkey_enc(&aes, key, 128) : mbedtls_aes_setkey_dec(&aes, key, 128);
    for (size_t i = 0; rc == 0 && i < len; i += 16)
        rc = mbedtls_aes_crypt_ecb(&aes, encrypt ? MBEDTLS_AES_ENCRYPT : MBEDTLS_AES_DECRYPT, in + i, out + i);
    mbedtls_aes_free(&aes);
    return rc;
}
