#pragma once
/* Opaque mutex used by MBEDTLS_THREADING_ALT (implemented in src/core/mbedtls_threading.cpp). */
typedef struct mbedtls_threading_mutex_t { void *impl; char is_valid; } mbedtls_threading_mutex_t;
