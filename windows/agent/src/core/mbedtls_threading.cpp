// MBEDTLS_THREADING_ALT implementation backed by std::mutex (portable: Windows + POSIX).
#include <mbedtls/threading.h>

#include <mutex>
#include <new>

namespace orion::crypto {

static void mInit(mbedtls_threading_mutex_t* m) {
    if (!m) return;
    m->impl = new (std::nothrow) std::mutex();
    m->is_valid = m->impl != nullptr;
}
static void mFree(mbedtls_threading_mutex_t* m) {
    if (!m || !m->is_valid) return;
    delete static_cast<std::mutex*>(m->impl);
    m->impl = nullptr;
    m->is_valid = 0;
}
static int mLock(mbedtls_threading_mutex_t* m) {
    if (!m || !m->is_valid) return MBEDTLS_ERR_THREADING_BAD_INPUT_DATA;
    static_cast<std::mutex*>(m->impl)->lock();
    return 0;
}
static int mUnlock(mbedtls_threading_mutex_t* m) {
    if (!m || !m->is_valid) return MBEDTLS_ERR_THREADING_BAD_INPUT_DATA;
    static_cast<std::mutex*>(m->impl)->unlock();
    return 0;
}

void installMbedtlsThreading() {
    static std::once_flag once;
    std::call_once(once, [] { mbedtls_threading_set_alt(mInit, mFree, mLock, mUnlock); });
}

}  // namespace orion::crypto
