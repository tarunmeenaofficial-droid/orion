// Safe file naming and path resolution for file transfer.
#pragma once
#include <filesystem>
#include <optional>
#include <string>

namespace orion::paths {

namespace fs = std::filesystem;

// UTF-8 <-> filesystem path (Windows paths are UTF-16 internally).
fs::path fromUtf8(const std::string& s);
std::string toUtf8(const fs::path& p);

// Turns an arbitrary client-supplied name into a safe single path component:
// replaces separators/illegal/control characters with '_', strips trailing dots/spaces,
// escapes Windows reserved device names, limits length. Returns "" if nothing usable remains.
std::string sanitizeFileName(const std::string& name);

// Picks "name.ext", "name (1).ext", ... that does not exist in dir.
fs::path uniqueDestination(const fs::path& dir, const std::string& safeName);

// Resolves a client-supplied relative path ("a/b/c.txt") under root. Every component must
// already be a safe name; no "..", no absolute paths, no symlinks/reparse points anywhere
// between root and target. Returns nullopt when rejected.
std::optional<fs::path> resolveUnder(const fs::path& root, const std::string& relative);

}  // namespace orion::paths
