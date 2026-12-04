// Byte-exact, resumable, checksummed file transfer (see docs/PROTOCOL.md "Files").
#pragma once
#include <atomic>
#include <filesystem>
#include <fstream>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <vector>

#include "crypto.hpp"
#include "frame.hpp"

namespace orion {

namespace fs = std::filesystem;

// Maps a destination key ("downloads", "pictures", ...) to a directory the user owns.
using RootResolver = std::function<std::optional<fs::path>(const std::string& key)>;
// Applies the original creation / modification times (ms since 1970, 0 = unknown) to a received file.
using TimeSetter = std::function<void(const fs::path& file, int64_t createdMs, int64_t modifiedMs)>;

// Every destination key the agent accepts. The "iphone-*" keys are sub-folders of Downloads:
//   iphone-videos -> Downloads\iPhone Videos, iphone-images -> Downloads\iPhone Images,
//   iphone-files  -> Downloads\iPhone Files
const std::vector<std::string>& destinationKeys();
// Resolves a destination key using `base` for the user folders; `create` makes iPhone sub-folders.
std::optional<fs::path> resolveDestination(const RootResolver& base, const std::string& key, bool create);

constexpr size_t kChunkSize = 4 * 1024 * 1024;  // max upload chunk (the iPhone sends 4 MiB over the cable, 1 MiB over Wi-Fi)
constexpr const char* kPartialDirName = ".orion-partial";

bool validTransferId(const std::string& tid);

class UploadReceiver {
public:
    explicit UploadReceiver(RootResolver roots, TimeSetter times = nullptr) : roots_(std::move(roots)), times_(std::move(times)) {}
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
        int64_t createdMs = 0, modifiedMs = 0;
        std::ofstream out;
        std::unique_ptr<crypto::Sha256> hash;
    };
    Active& get(const std::string& tid);
    void discard(Active& a);
    RootResolver roots_;
    TimeSetter times_;
    std::map<std::string, std::unique_ptr<Active>> active_;
};

// Streams root/relative from `offset` as file.data frames, then file.eof with the SHA-256
// of the whole file. maxBytesPerSec = 0 means unlimited. Returns false on I/O or cancel.
// Segmented upload: one file arriving in fixed-size blocks, in any order, over several connections
// at the same time (e.g. USB cable + Wi-Fi). Shared by all connections of the agent. The file is
// pre-sized on disk, blocks are written where they belong, and at the end the whole file is read back
// from disk and its SHA-256 compared with the iPhone's, so "done" always means byte-identical.
class SegmentedUploads {
public:
    explicit SegmentedUploads(RootResolver roots, TimeSetter times = nullptr) : roots_(std::move(roots)), times_(std::move(times)) {}
    json open(const json& h);                       // {tid,name,size,block,dest,created?,modified?} -> file.seg.ready{missing:[[a,b],..]}
    void chunk(const json& h, const Bytes& body);   // {tid, offset} + one block
    json end(const json& h);                        // {tid, sha256} -> file.done (or "incomplete" with missing ranges)
    void cancel(const json& h);
    size_t activeCount();

private:
    struct Up {
        std::mutex mu;
        std::string tid, safeName, dest;
        fs::path dir, part;
        uint64_t size = 0, block = 0, haveCount = 0;
        int64_t createdMs = 0, modifiedMs = 0;
        std::vector<bool> have;
        std::fstream f;
        std::atomic<uint64_t> lastUseMs{0};  // read by the cleanup without the upload's lock
        bool finishing = false;
    };
    std::shared_ptr<Up> find(const std::string& tid);
    static json missingRanges(const Up& u);
    RootResolver roots_;
    TimeSetter times_;
    std::mutex mu_;
    std::map<std::string, std::shared_ptr<Up>> ups_;
};

// Batch verification at the end: {dest, name, sha256, size} -> {verified, reason}. Reads the saved
// file back from disk and compares its SHA-256 with the iPhone's original.
json verifySavedFile(const RootResolver& roots, const json& h);

// Before a batch: free space of a destination folder's drive. {dest} -> {free, total}
json destinationSpace(const RootResolver& roots, const json& h);

// Which of these files are already in the destination folder (same name and same size), so a
// batch sent again only moves what's missing. {dest, files:[{name,size}]} -> {have:[bool,...]}
json filesPresent(const RootResolver& roots, const json& h);

bool sendFile(Stream& s, const fs::path& file, const std::string& tid, uint64_t offset, uint64_t maxBytesPerSec,
              const std::atomic<bool>& cancel, std::string& err);

json listDirectory(const fs::path& dir, size_t maxEntries = 2000);

// Removes partial uploads older than maxAgeHours under root/.orion-partial.
void cleanupStalePartials(const fs::path& root, int maxAgeHours = 168);

}  // namespace orion
