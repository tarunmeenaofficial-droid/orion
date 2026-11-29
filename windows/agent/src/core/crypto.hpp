// Orion Agent — crypto helpers. All primitives come from mbedTLS; nothing is hand-rolled.
#pragma once
#include <cstdint>
#include <memory>
#include <string>

#include "util.hpp"

namespace orion::crypto {

// Must be called once at startup (psa_crypto_init + threading hooks + DRBG seed).
bool init();
bool randomBytes(uint8_t* out, size_t n);
Bytes randomBytes(size_t n);
std::string randomDigits(size_t n);  // uniform, rejection sampled
std::string randomHex(size_t nBytes);

// Thread-safe RNG callback compatible with mbedTLS f_rng.
int rngCallback(void* ctx, unsigned char* out, size_t len);

class Sha256 {
public:
    Sha256();
    ~Sha256();
    Sha256(const Sha256&) = delete;
    Sha256& operator=(const Sha256&) = delete;
    void update(const void* data, size_t n);
    Bytes finish();          // 32 bytes
    std::string finishHex(); // 64 lowercase hex chars
private:
    struct Impl;
    std::unique_ptr<Impl> d;
};
Bytes sha256(const void* data, size_t n);
inline Bytes sha256(const Bytes& b) { return sha256(b.data(), b.size()); }

// 6-digit short authentication string shown on both devices during pairing.
std::string pairingSas(const std::string& agentFpHex, const std::string& clientFpHex, const std::string& nonce);

// Self-signed server identity (EC P-256). PEM strings.
struct Identity {
    std::string certPem;
    std::string keyPem;
    std::string fingerprintHex;  // SHA-256 of DER cert
};
bool generateIdentity(const std::string& commonName, Identity& out);
bool fingerprintOfPem(const std::string& certPem, std::string& fpHex);

}  // namespace orion::crypto
