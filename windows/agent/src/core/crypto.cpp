#include "crypto.hpp"

#include <mbedtls/ctr_drbg.h>
#include <mbedtls/ecp.h>
#include <mbedtls/entropy.h>
#include <mbedtls/pk.h>
#include <mbedtls/sha256.h>
#include <mbedtls/x509_crt.h>
#include <psa/crypto.h>

#include <algorithm>
#include <cstring>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <bcrypt.h>
#endif

namespace orion::crypto {

void installMbedtlsThreading();  // mbedtls_threading.cpp

namespace {
std::mutex g_rngMutex;
mbedtls_entropy_context g_entropy;
mbedtls_ctr_drbg_context g_drbg;
bool g_ready = false;
}  // namespace

bool init() {
    if (g_ready) return true;
    installMbedtlsThreading();
    if (psa_crypto_init() != PSA_SUCCESS) {
        OLOGE("psa_crypto_init failed");
        return false;
    }
    mbedtls_entropy_init(&g_entropy);
    mbedtls_ctr_drbg_init(&g_drbg);
    const char* pers = "orion-agent";
    if (mbedtls_ctr_drbg_seed(&g_drbg, mbedtls_entropy_func, &g_entropy, (const unsigned char*)pers, strlen(pers)) != 0) {
        OLOGE("ctr_drbg_seed failed");
        return false;
    }
    mbedtls_ctr_drbg_set_prediction_resistance(&g_drbg, MBEDTLS_CTR_DRBG_PR_OFF);
    g_ready = true;
    return true;
}

int rngCallback(void*, unsigned char* out, size_t len) {
    std::lock_guard<std::mutex> lk(g_rngMutex);
    // ctr_drbg limits a single request size; loop.
    while (len) {
        size_t n = len > MBEDTLS_CTR_DRBG_MAX_REQUEST ? MBEDTLS_CTR_DRBG_MAX_REQUEST : len;
        int rc = mbedtls_ctr_drbg_random(&g_drbg, out, n);
        if (rc) return rc;
        out += n;
        len -= n;
    }
    return 0;
}

bool randomBytes(uint8_t* out, size_t n) { return rngCallback(nullptr, out, n) == 0; }

Bytes randomBytes(size_t n) {
    Bytes b(n);
    if (!randomBytes(b.data(), n)) b.clear();
    return b;
}

std::string randomDigits(size_t n) {
    std::string s;
    while (s.size() < n) {
        uint8_t b;
        if (!randomBytes(&b, 1)) return {};
        if (b >= 250) continue;  // rejection sampling avoids modulo bias
        s.push_back((char)('0' + (b % 10)));
    }
    return s;
}

std::string randomHex(size_t nBytes) { return toHex(randomBytes(nBytes)); }

#ifdef _WIN32
// Windows' own SHA-256 (CNG / SymCrypt) uses the CPU's SHA instructions: about 6-7x faster than the
// portable code, which matters when whole batches of videos are read back and checked. Falls back
// to mbedTLS if CNG is unavailable.
namespace {
BCRYPT_ALG_HANDLE cngSha256() {
    static BCRYPT_ALG_HANDLE alg = [] {
        BCRYPT_ALG_HANDLE a = nullptr;
        if (BCryptOpenAlgorithmProvider(&a, BCRYPT_SHA256_ALGORITHM, nullptr, 0) != 0) a = nullptr;
        return a;
    }();
    return alg;
}
}  // namespace

struct Sha256::Impl {
    BCRYPT_HASH_HANDLE h = nullptr;
    mbedtls_sha256_context c;
};
Sha256::Sha256() : d(new Impl) {
    mbedtls_sha256_init(&d->c);
    if (BCRYPT_ALG_HANDLE a = cngSha256()) {
        if (BCryptCreateHash(a, &d->h, nullptr, 0, nullptr, 0, 0) != 0) d->h = nullptr;
    }
    if (!d->h) mbedtls_sha256_starts(&d->c, 0);
}
Sha256::~Sha256() {
    if (d->h) BCryptDestroyHash(d->h);
    mbedtls_sha256_free(&d->c);
}
void Sha256::update(const void* data, size_t n) {
    if (!d->h) {
        mbedtls_sha256_update(&d->c, (const unsigned char*)data, n);
        return;
    }
    auto p = (PUCHAR)data;
    while (n > 0) {
        ULONG part = (ULONG)std::min<size_t>(n, 1u << 30);
        BCryptHashData(d->h, p, part, 0);
        p += part;
        n -= part;
    }
}
Bytes Sha256::finish() {
    Bytes out(32);
    if (d->h) {
        BCryptFinishHash(d->h, out.data(), 32, 0);
        BCryptDestroyHash(d->h);
        d->h = nullptr;
        mbedtls_sha256_starts(&d->c, 0);  // object stays usable (as with mbedTLS)
    } else {
        mbedtls_sha256_finish(&d->c, out.data());
    }
    return out;
}
#else
struct Sha256::Impl {
    mbedtls_sha256_context c;
};
Sha256::Sha256() : d(new Impl) {
    mbedtls_sha256_init(&d->c);
    mbedtls_sha256_starts(&d->c, 0);
}
Sha256::~Sha256() { mbedtls_sha256_free(&d->c); }
void Sha256::update(const void* data, size_t n) { mbedtls_sha256_update(&d->c, (const unsigned char*)data, n); }
Bytes Sha256::finish() {
    Bytes out(32);
    mbedtls_sha256_finish(&d->c, out.data());
    return out;
}
#endif
std::string Sha256::finishHex() { return toHex(finish()); }

Bytes sha256(const void* data, size_t n) {
    Sha256 h;
    h.update(data, n);
    return h.finish();
}

std::string pairingSas(const std::string& agentFpHex, const std::string& clientFpHex, const std::string& nonce) {
    std::string in = "orion-sas-v1|" + agentFpHex + "|" + clientFpHex + "|" + nonce;
    Bytes h = sha256(in.data(), in.size());
    uint32_t v = ((uint32_t)h[0] << 24) | ((uint32_t)h[1] << 16) | ((uint32_t)h[2] << 8) | h[3];
    char buf[8];
    snprintf(buf, sizeof buf, "%06u", (unsigned)(v % 1000000u));
    return buf;
}

bool fingerprintOfPem(const std::string& certPem, std::string& fpHex) {
    mbedtls_x509_crt crt;
    mbedtls_x509_crt_init(&crt);
    int rc = mbedtls_x509_crt_parse(&crt, (const unsigned char*)certPem.c_str(), certPem.size() + 1);
    if (rc == 0) fpHex = toHex(sha256(crt.raw.p, crt.raw.len));
    mbedtls_x509_crt_free(&crt);
    return rc == 0;
}

bool generateIdentity(const std::string& commonName, Identity& out) {
    mbedtls_pk_context key;
    mbedtls_x509write_cert crt;
    mbedtls_pk_init(&key);
    mbedtls_x509write_crt_init(&crt);
    bool ok = false;
    std::string subject = "CN=" + commonName + ",O=Orion";
    unsigned char serial[16];
    std::vector<unsigned char> buf(8192);
    do {
        if (mbedtls_pk_setup(&key, mbedtls_pk_info_from_type(MBEDTLS_PK_ECKEY))) break;
        if (mbedtls_ecp_gen_key(MBEDTLS_ECP_DP_SECP256R1, mbedtls_pk_ec(key), rngCallback, nullptr)) break;
        if (!randomBytes(serial, sizeof serial)) break;
        serial[0] = (serial[0] & 0x3f) | 0x40;  // positive INTEGER, no leading zero byte (strict DER parsers)
        mbedtls_x509write_crt_set_version(&crt, MBEDTLS_X509_CRT_VERSION_3);
        mbedtls_x509write_crt_set_md_alg(&crt, MBEDTLS_MD_SHA256);
        mbedtls_x509write_crt_set_subject_key(&crt, &key);
        mbedtls_x509write_crt_set_issuer_key(&crt, &key);
        if (mbedtls_x509write_crt_set_serial_raw(&crt, serial, sizeof serial)) break;
        if (mbedtls_x509write_crt_set_subject_name(&crt, subject.c_str())) break;
        if (mbedtls_x509write_crt_set_issuer_name(&crt, subject.c_str())) break;
        if (mbedtls_x509write_crt_set_validity(&crt, "20250101000000", "20491231235959")) break;
        if (mbedtls_x509write_crt_set_basic_constraints(&crt, 0, -1)) break;
        if (mbedtls_x509write_crt_pem(&crt, buf.data(), buf.size(), rngCallback, nullptr)) break;
        out.certPem = (const char*)buf.data();
        std::fill(buf.begin(), buf.end(), 0);
        if (mbedtls_pk_write_key_pem(&key, buf.data(), buf.size())) break;
        out.keyPem = (const char*)buf.data();
        std::fill(buf.begin(), buf.end(), 0);
        ok = fingerprintOfPem(out.certPem, out.fingerprintHex);
    } while (false);
    mbedtls_x509write_crt_free(&crt);
    mbedtls_pk_free(&key);
    return ok;
}

}  // namespace orion::crypto
