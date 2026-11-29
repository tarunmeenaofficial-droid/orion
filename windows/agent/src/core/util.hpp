// Orion Agent — small shared utilities (portable).
#pragma once
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

namespace orion {

using Bytes = std::vector<uint8_t>;

inline uint64_t monotonicMs() {
    using namespace std::chrono;
    return (uint64_t)duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}
inline int64_t unixMs() {
    using namespace std::chrono;
    return (int64_t)duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

std::string toHex(const uint8_t* p, size_t n);
inline std::string toHex(const Bytes& b) { return toHex(b.data(), b.size()); }
bool fromHex(std::string_view s, Bytes& out);
std::string base64url(const uint8_t* p, size_t n);
inline std::string base64url(const Bytes& b) { return base64url(b.data(), b.size()); }
bool constantTimeEquals(std::string_view a, std::string_view b);

// Thread-safe logger. Never pass secrets (keys, PINs, nonces, passwords) to it.
enum class LogLevel { Debug, Info, Warn, Error };
void logSetFile(const std::string& path);
void logWrite(LogLevel lvl, const char* fmt, ...)
#if defined(__GNUC__)
    __attribute__((format(printf, 2, 3)))
#endif
    ;
#define OLOGD(...) ::orion::logWrite(::orion::LogLevel::Debug, __VA_ARGS__)
#define OLOGI(...) ::orion::logWrite(::orion::LogLevel::Info, __VA_ARGS__)
#define OLOGW(...) ::orion::logWrite(::orion::LogLevel::Warn, __VA_ARGS__)
#define OLOGE(...) ::orion::logWrite(::orion::LogLevel::Error, __VA_ARGS__)

}  // namespace orion
