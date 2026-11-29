#include "paths.hpp"

#include <algorithm>
#include <cctype>
#include <system_error>

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#endif

namespace orion::paths {

fs::path fromUtf8(const std::string& s) {
    return fs::path(std::u8string(reinterpret_cast<const char8_t*>(s.data()), s.size()));
}

std::string toUtf8(const fs::path& p) {
    std::u8string u = p.u8string();
    return std::string(reinterpret_cast<const char*>(u.data()), u.size());
}

// True for symlinks and, on Windows, any reparse point (junctions, mount points, cloud stubs
// excluded only if they are directories we explicitly trust - we trust none).
static bool isLinkLike(const fs::path& p) {
    std::error_code ec;
    auto st = fs::symlink_status(p, ec);
    if (!ec && fs::is_symlink(st)) return true;
#if defined(_WIN32)
    DWORD a = GetFileAttributesW(p.c_str());
    if (a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_REPARSE_POINT)) return true;
#endif
    return false;
}

static bool isReservedWindowsName(const std::string& n) {
    std::string base = n.substr(0, n.find('.'));
    while (!base.empty() && (base.back() == ' ')) base.pop_back();
    std::string up;
    for (char c : base) up.push_back((char)std::toupper((unsigned char)c));
    static const char* fixed[] = {"CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"};
    for (auto f : fixed)
        if (up == f) return true;
    if (up.size() == 4 && (up.rfind("COM", 0) == 0 || up.rfind("LPT", 0) == 0)) {
        char d = up[3];
        if (d >= '0' && d <= '9') return true;
    }
    return false;
}

// Truncates to at most maxBytes without splitting a UTF-8 sequence.
static std::string truncateUtf8(const std::string& s, size_t maxBytes) {
    if (s.size() <= maxBytes) return s;
    size_t cut = maxBytes;
    while (cut > 0 && ((unsigned char)s[cut] & 0xC0) == 0x80) cut--;
    return s.substr(0, cut);
}

std::string sanitizeFileName(const std::string& name) {
    std::string out;
    out.reserve(name.size());
    for (unsigned char c : name) {
        if (c < 0x20 || c == 0x7F || c == '/' || c == '\\' || c == ':' || c == '*' || c == '?' || c == '"' || c == '<' ||
            c == '>' || c == '|')
            out.push_back('_');
        else
            out.push_back((char)c);
    }
    while (!out.empty() && (out.back() == '.' || out.back() == ' ')) out.pop_back();
    size_t lead = 0;
    while (lead < out.size() && out[lead] == ' ') lead++;
    out.erase(0, lead);
    if (out.empty() || out == "." || out == "..") return {};
    if (isReservedWindowsName(out)) out = "_" + out;
    // Keep extension when truncating: NTFS allows 255 UTF-16 units; 200 UTF-8 bytes is safe.
    if (out.size() > 200) {
        size_t dot = out.rfind('.');
        std::string ext = (dot != std::string::npos && out.size() - dot <= 16) ? out.substr(dot) : "";
        out = truncateUtf8(out.substr(0, out.size() - ext.size()), 200 - ext.size()) + ext;
    }
    return out;
}

fs::path uniqueDestination(const fs::path& dir, const std::string& safeName) {
    fs::path candidate = dir / fromUtf8(safeName);
    std::error_code ec;
    if (!fs::exists(fs::symlink_status(candidate, ec))) return candidate;
    std::string stem = safeName, ext;
    size_t dot = safeName.rfind('.');
    if (dot != std::string::npos && dot > 0) {
        stem = safeName.substr(0, dot);
        ext = safeName.substr(dot);
    }
    for (int i = 1; i < 100000; i++) {
        candidate = dir / fromUtf8(stem + " (" + std::to_string(i) + ")" + ext);
        if (!fs::exists(fs::symlink_status(candidate, ec))) return candidate;
    }
    return {};
}

std::optional<fs::path> resolveUnder(const fs::path& root, const std::string& relative) {
    std::error_code ec;
    fs::path canonRoot = fs::weakly_canonical(root, ec);
    if (ec) return std::nullopt;
    fs::path cur = canonRoot;
    if (relative.empty()) return cur;
    size_t start = 0;
    while (start <= relative.size()) {
        size_t slash = relative.find('/', start);
        std::string comp = relative.substr(start, slash == std::string::npos ? std::string::npos : slash - start);
        if (comp.empty() || comp != sanitizeFileName(comp)) return std::nullopt;  // rejects "..", "C:", "\\"
        cur /= fromUtf8(comp);
        if (isLinkLike(cur)) return std::nullopt;
        if (slash == std::string::npos) break;
        start = slash + 1;
    }
    // Defense in depth: lexical containment check after normalization.
    fs::path norm = cur.lexically_normal();
    auto r = norm.lexically_relative(canonRoot);
    if (r.empty() || *r.begin() == "..") return std::nullopt;
    return norm;
}

}  // namespace orion::paths
