#include "util.hpp"

#include <cstdarg>
#include <ctime>

namespace orion {

std::string toHex(const uint8_t* p, size_t n) {
    static const char* d = "0123456789abcdef";
    std::string s;
    s.resize(n * 2);
    for (size_t i = 0; i < n; i++) {
        s[2 * i] = d[p[i] >> 4];
        s[2 * i + 1] = d[p[i] & 15];
    }
    return s;
}

static int hexVal(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

bool fromHex(std::string_view s, Bytes& out) {
    if (s.size() % 2) return false;
    out.clear();
    out.reserve(s.size() / 2);
    for (size_t i = 0; i < s.size(); i += 2) {
        int h = hexVal(s[i]), l = hexVal(s[i + 1]);
        if (h < 0 || l < 0) return false;
        out.push_back((uint8_t)((h << 4) | l));
    }
    return true;
}

std::string base64url(const uint8_t* p, size_t n) {
    static const char* t = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    std::string o;
    o.reserve((n + 2) / 3 * 4);
    size_t i = 0;
    for (; i + 2 < n; i += 3) {
        uint32_t v = (p[i] << 16) | (p[i + 1] << 8) | p[i + 2];
        o += t[(v >> 18) & 63]; o += t[(v >> 12) & 63]; o += t[(v >> 6) & 63]; o += t[v & 63];
    }
    if (n - i == 1) {
        uint32_t v = p[i] << 16;
        o += t[(v >> 18) & 63]; o += t[(v >> 12) & 63];
    } else if (n - i == 2) {
        uint32_t v = (p[i] << 16) | (p[i + 1] << 8);
        o += t[(v >> 18) & 63]; o += t[(v >> 12) & 63]; o += t[(v >> 6) & 63];
    }
    return o;
}

bool constantTimeEquals(std::string_view a, std::string_view b) {
    if (a.size() != b.size()) return false;
    unsigned char r = 0;
    for (size_t i = 0; i < a.size(); i++) r |= (unsigned char)(a[i] ^ b[i]);
    return r == 0;
}

static std::mutex g_logMutex;
static FILE* g_logFile = nullptr;

void logSetFile(const std::string& path) {
    std::lock_guard<std::mutex> lk(g_logMutex);
    if (g_logFile && g_logFile != stderr) fclose(g_logFile);
    g_logFile = fopen(path.c_str(), "a");
}

void logWrite(LogLevel lvl, const char* fmt, ...) {
    static const char* names[] = {"DBG", "INF", "WRN", "ERR"};
#ifdef NDEBUG
    if (lvl == LogLevel::Debug) return;
#endif
    char msg[2048];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    std::time_t now = std::time(nullptr);
    char ts[32];
    std::tm tmv{};
#if defined(_WIN32)
    localtime_s(&tmv, &now);
#else
    localtime_r(&now, &tmv);
#endif
    std::strftime(ts, sizeof ts, "%Y-%m-%d %H:%M:%S", &tmv);
    std::lock_guard<std::mutex> lk(g_logMutex);
    FILE* f = g_logFile ? g_logFile : stderr;
    fprintf(f, "%s [%s] %s\n", ts, names[(int)lvl], msg);
    fflush(f);
}

}  // namespace orion
