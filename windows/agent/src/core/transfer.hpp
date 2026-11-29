// Byte-exact, resumable, checksummed file transfer (see docs/PROTOCOL.md "Files").
#pragma once
#include <atomic>
#include <filesystem>
#include <fstream>
#include <functional>
#include <map>
#include <memory>
#include <optional>

#include "crypto.hpp"
#include "frame.hpp"

namespace orion {

namespace fs = std::filesystem;

// Maps a destination key ("downloads", "pictures", ...) to a directory the user owns.
using RootResolver = std::function<std::optional<fs::path>(const std::string& key)>;

constexpr size_t kChunkSize = 1024 * 1024;
constexpr const char* kPartialDirName = ".orion-partial";

bool validTransferId(const std::string& tid);

class UploadReceiver {
public:
    explicit UploadReceiver(RootResolver roots) : roots_(std::move(roots)) {}
    ~UploadReceiver();
    json offer(const json& h);                       // -> {t:"file.accept", tid, offset}
    void chunk(const json& h, const Bytes& body);    // throws ApiError
    json end(const json& h);                         // -> {t:"file.done", tid, path, sha256, size}
    void cancel(const json& h);
    size_t activeCount() const { return active_.size(); }

private:
    struct Active {
        std::string tid, safeName, expectedSha;
        fs::path dir, partPath, metaPath;
        uint64_t size = 0, offset = 0;
        std::ofstream out;
        std::unique_ptr<crypto::Sha256> hash;
    };
    Active& get(const std::string& tid);
    void discard(Active& a);
    RootResolver roots_;
    std::map<std::string, std::unique_ptr<Active>> active_;
};

// Streams root/relative from `offset` as file.data frames, then file.eof with the SHA-256
// of the whole file. maxBytesPerSec = 0 means unlimited. Returns false on I/O or cancel.
bool sendFile(Stream& s, const fs::path& file, const std::string& tid, uint64_t offset, uint64_t maxBytesPerSec,
              const std::atomic<bool>& cancel, std::string& err);

json listDirectory(const fs::path& dir, size_t maxEntries = 2000);

// Removes partial uploads older than maxAgeHours under root/.orion-partial.
void cleanupStalePartials(const fs::path& root, int maxAgeHours = 168);

}  // namespace orion
