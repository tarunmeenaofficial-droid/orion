// Off-device tests for the iOS native C layer: orion_crypto (pairing primitives) and a
// GameStream/Sunshine pairing handshake simulation using the same steps as MoonlightPairing.swift.
#include <stdio.h>
#include <string.h>

#include "../ios/Orion/Native/orion_crypto.h"
#include "../ios/Orion/Native/orion_stream.h"

static int fails = 0, passes = 0;
#define CHECK(c) do { if (c) passes++; else { fails++; fprintf(stderr, "  FAIL %s:%d %s\n", __FILE__, __LINE__, #c); } } while (0)

typedef struct { uint8_t cert[4096]; size_t certLen; uint8_t key[4096]; size_t keyLen; } Ident;

static void derToPem(const uint8_t* der, size_t n, char* out) {
    static const char* t = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    char* o = out + sprintf(out, "-----BEGIN CERTIFICATE-----\n");
    size_t i, col = 0;
    for (i = 0; i + 2 < n; i += 3) {
        unsigned v = der[i] << 16 | der[i + 1] << 8 | der[i + 2];
        *o++ = t[v >> 18 & 63]; *o++ = t[v >> 12 & 63]; *o++ = t[v >> 6 & 63]; *o++ = t[v & 63];
        if ((col += 4) == 64) { *o++ = '\n'; col = 0; }
    }
    if (n - i == 1) { unsigned v = der[i] << 16; *o++ = t[v >> 18 & 63]; *o++ = t[v >> 12 & 63]; *o++ = '='; *o++ = '='; }
    if (n - i == 2) { unsigned v = der[i] << 16 | der[i + 1] << 8; *o++ = t[v >> 18 & 63]; *o++ = t[v >> 12 & 63]; *o++ = t[v >> 6 & 63]; *o++ = '='; }
    sprintf(o, "\n-----END CERTIFICATE-----\n");
}

int main(void) {
    printf("[native] identity\n");
    Ident client, server;
    CHECK(oc_generate_identity(client.cert, sizeof client.cert, &client.certLen, client.key, sizeof client.key, &client.keyLen) == 0);
    CHECK(oc_generate_identity(server.cert, sizeof server.cert, &server.certLen, server.key, sizeof server.key, &server.keyLen) == 0);
    CHECK(client.certLen > 600 && client.keyLen > 1000);

    printf("[native] pem/der, signature extraction\n");
    char pem[8192];
    derToPem(server.cert, server.certLen, pem);
    uint8_t der[4096]; size_t derLen = 0;
    CHECK(oc_pem_to_der(pem, strlen(pem), der, sizeof der, &derLen) == 0 && derLen == server.certLen && !memcmp(der, server.cert, derLen));
    uint8_t csig[512]; size_t csigLen = 0;
    CHECK(oc_cert_signature(client.cert, client.certLen, csig, sizeof csig, &csigLen) == 0 && csigLen == 256);

    printf("[native] sign/verify, aes\n");
    uint8_t msg[] = "hello sunshine", sig[512]; size_t sigLen = 0;
    CHECK(oc_sign_sha256(client.key, client.keyLen, msg, sizeof msg, sig, sizeof sig, &sigLen) == 0 && sigLen == 256);
    CHECK(oc_verify_sha256(client.cert, client.certLen, msg, sizeof msg, sig, sigLen) == 0);
    msg[0] ^= 1;
    CHECK(oc_verify_sha256(client.cert, client.certLen, msg, sizeof msg, sig, sigLen) != 0);
    CHECK(oc_verify_sha256(server.cert, server.certLen, msg, sizeof msg, sig, sigLen) != 0);
    // FIPS-197 AES-128 test vector.
    uint8_t k[16] = {0x00,0x01,0x02,0x03,0x04,0x05,0x06,0x07,0x08,0x09,0x0a,0x0b,0x0c,0x0d,0x0e,0x0f};
    uint8_t pt[16] = {0x00,0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0xaa,0xbb,0xcc,0xdd,0xee,0xff};
    uint8_t ct[16], expect[16] = {0x69,0xc4,0xe0,0xd8,0x6a,0x7b,0x04,0x30,0xd8,0xcd,0xb7,0x80,0x70,0xb4,0xc5,0x5a}, back[16];
    CHECK(oc_aes128_ecb(k, 1, pt, 16, ct) == 0 && !memcmp(ct, expect, 16));
    CHECK(oc_aes128_ecb(k, 0, ct, 16, back) == 0 && !memcmp(back, pt, 16));
    CHECK(oc_aes128_ecb(k, 1, pt, 15, ct) != 0);

    printf("[native] GameStream pairing handshake (client <-> simulated Sunshine)\n");
    const char* pin = "4821";
    uint8_t salt[16]; oc_random(salt, 16);
    uint8_t saltedPin[20]; memcpy(saltedPin, salt, 16); memcpy(saltedPin + 16, pin, 4);
    uint8_t h[32], aesKey[16];
    oc_sha256(saltedPin, 20, h); memcpy(aesKey, h, 16);  // both sides derive the same key from salt+PIN
    // Stage 2: client challenge
    uint8_t clientChallenge[16], encCC[16], decCC[16];
    oc_random(clientChallenge, 16);
    oc_aes128_ecb(aesKey, 1, clientChallenge, 16, encCC);
    oc_aes128_ecb(aesKey, 0, encCC, 16, decCC);  // server side
    uint8_t serverSecret[16], serverChallenge[16]; oc_random(serverSecret, 16); oc_random(serverChallenge, 16);
    uint8_t ssig[512]; size_t ssigLen = 0;
    oc_cert_signature(server.cert, server.certLen, ssig, sizeof ssig, &ssigLen);
    uint8_t in1[16 + 512 + 16]; size_t n1 = 0;
    memcpy(in1, decCC, 16); n1 += 16; memcpy(in1 + n1, ssig, ssigLen); n1 += ssigLen; memcpy(in1 + n1, serverSecret, 16); n1 += 16;
    uint8_t serverResp[48]; oc_sha256(in1, n1, serverResp); memcpy(serverResp + 32, serverChallenge, 16);
    uint8_t encSR[48], decSR[48];
    oc_aes128_ecb(aesKey, 1, serverResp, 48, encSR);
    // Client: decrypt server response
    oc_aes128_ecb(aesKey, 0, encSR, 48, decSR);
    CHECK(!memcmp(decSR + 32, serverChallenge, 16));
    // Stage 3: client answers server challenge
    uint8_t clientSecret[16]; oc_random(clientSecret, 16);
    uint8_t in2[16 + 512 + 16]; size_t n2 = 0;
    memcpy(in2, decSR + 32, 16); n2 += 16; memcpy(in2 + n2, csig, csigLen); n2 += csigLen; memcpy(in2 + n2, clientSecret, 16); n2 += 16;
    uint8_t chash[32], encCH[32], serverSeesCH[32];
    oc_sha256(in2, n2, chash);
    oc_aes128_ecb(aesKey, 1, chash, 32, encCH);
    oc_aes128_ecb(aesKey, 0, encCH, 32, serverSeesCH);
    // Stage 4: server sends secret + signature; client verifies with the server cert
    uint8_t secSig[512]; size_t secSigLen = 0;
    CHECK(oc_sign_sha256(server.key, server.keyLen, serverSecret, 16, secSig, sizeof secSig, &secSigLen) == 0);
    CHECK(oc_verify_sha256(server.cert, server.certLen, serverSecret, 16, secSig, secSigLen) == 0);
    // Client checks the server knew the PIN: SHA256(clientChallenge | serverCertSig | serverSecret) == first 32 bytes
    uint8_t in3[16 + 512 + 16]; size_t n3 = 0, mine;
    memcpy(in3, clientChallenge, 16); n3 += 16; memcpy(in3 + n3, ssig, ssigLen); n3 += ssigLen; memcpy(in3 + n3, serverSecret, 16); n3 += 16;
    uint8_t expectResp[32]; oc_sha256(in3, n3, expectResp);
    CHECK(!memcmp(expectResp, decSR, 32));
    // Server checks client knew the PIN and owns the key
    uint8_t in4[16 + 512 + 16]; size_t n4 = 0;
    memcpy(in4, serverChallenge, 16); n4 += 16; memcpy(in4 + n4, csig, csigLen); n4 += csigLen; memcpy(in4 + n4, clientSecret, 16); n4 += 16;
    uint8_t serverExpect[32]; oc_sha256(in4, n4, serverExpect);
    CHECK(!memcmp(serverExpect, serverSeesCH, 32));
    uint8_t cSecSig[512]; size_t cSecSigLen = 0;
    oc_sign_sha256(client.key, client.keyLen, clientSecret, 16, cSecSig, sizeof cSecSig, &cSecSigLen);
    CHECK(oc_verify_sha256(client.cert, client.certLen, clientSecret, 16, cSecSig, cSecSigLen) == 0);
    (void)mine;

    printf("\n%d passed, %d failed\n", passes, fails);
    return fails != 0;
}
