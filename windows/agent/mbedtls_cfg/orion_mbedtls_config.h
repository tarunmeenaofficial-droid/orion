/* Orion: additions on top of mbedTLS 3.6 default config (MBEDTLS_USER_CONFIG_FILE). */
#pragma once
/* PSA crypto + concurrent TLS handshakes from several threads need mutexes. */
#define MBEDTLS_THREADING_C
#define MBEDTLS_THREADING_ALT
/* Agent does not need these. */
#undef MBEDTLS_SSL_PROTO_DTLS
#undef MBEDTLS_SSL_DTLS_ANTI_REPLAY
#undef MBEDTLS_SSL_DTLS_HELLO_VERIFY
#undef MBEDTLS_SSL_DTLS_CLIENT_PORT_REUSE
#undef MBEDTLS_SSL_DTLS_CONNECTION_ID
#undef MBEDTLS_SSL_COOKIE_C
#undef MBEDTLS_TIMING_C
#undef MBEDTLS_SELF_TEST
