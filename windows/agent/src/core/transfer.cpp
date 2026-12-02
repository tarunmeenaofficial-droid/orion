#include "transfer.hpp"

#include <algorithm>
#include <cctype>
#include <map>

#include <thread>

#include "paths.hpp"

#if defined(_WIN32)
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#endif

namespace orion {

bool validTransferId(const std::string& tid) {
    if (tid.size() < 8 || tid.size() > 64) return false;
    for (char c : tid)
        if (!(std::isalnum((unsigned char)c) || c == '-')) return false;
    return true;
}

const std::vector<std::string>& destinationKeys() {
    static const std::vector<std::string> k = {"downloads", "documents", "pictures", "videos", "desktop",
                                               "iphone-videos", "iphone-images", "iphone-files"};
    return k;
}

std::optional<fs::path> resolveDestination(const RootResolver& base, const std::string& key, bool create) {
    static const std::map<std::string, const char*> sub = {
        {"iphone-videos", "iPhone Videos"}, {"iphone-images", "iPhone Images"}, {"iphone-files", "iPhone Files"}};
    auto it = sub.find(key);
    if (it == sub.end()) return base(key);
    auto dl = base("downloads");
    if (!dl) return std::nullopt;
    fs::path d = *dl / paths::fromUtf8(it->second);
    std::error_code ec;
    if (create) fs::create_directories(d, ec);
    if (!fs::is_directory(d, ec)) return std::nullopt;
    return d;
}

static bool validSha(const std::string& s) {
    if (s.size() != 64) return false;
    for (char c : s)
        if (!((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) return false;
    return true;
}

static fs::path partialDir(const fs::path& root) {
    fs::path d = root / kPartialDirName;
    std::error_code ec;
    fs::create_directories(d, ec);
#if defined(_WIN32)
    SetFileAttributesW(d.c_str(), FILE_ATTRIBUTE_HIDDEN);
#endif
    return d;
}

static bool hashPrefix(const fs::path& p, uint64_t len, crypto::Sha256& h) {
    std::ifstream in(p, std::ios::binary);
    if (!in) return false;
    std::vector<char> buf(kChunkSize);
    while (len > 0) {
        size_t want = (size_t)std::min<uint64_t>(len, buf.size());
        in.read(buf.data(), (std::streamsize)want);
        if ((size_t)in.gcount() != want) return false;
        h.update(buf.data(), want);
        len -= want;
    }
    return true;
}

UploadReceiver::~UploadReceiver() {
    // Keep partial files for resume; just close handles.
    for (auto& [tid, a] : active_)
        if (a->out.is_open()) a->out.close();
}

json UploadReceiver::offer(const json& h) {
    std::string tid = h.value("tid", std::string());
    std::string name = h.value("name", std::string());
    std::string sha = h.value("sha256", std::string());
    std::string dest = h.value("dest", std::string("downloads"));
    // Original timestamps from the iPhone (photo taken / file modified), ms since 1970. Optional.
    auto ms = [&](const char* k) -> int64_t {
        if (!h.contains(k) || !h[k].is_number_integer()) return 0;
        int64_t v = h[k].get<int64_t>();
        return v > 0 && v < 32503680000000LL ? v : 0;  // before year 3000
    };
    if (!h.contains("size") || !h["size"].is_number_unsigned()) throw ApiError("invalid", "size required");
    uint64_t size = h["size"].get<uint64_t>();
    if (!validTransferId(tid)) throw ApiError("invalid", "bad transfer id");
    // The checksum may come with the offer or, for single-pass streaming from the iPhone's photo
    // library (no temporary copy on the phone), with file.end. It's verified either way.
    if (!sha.empty() && !validSha(sha)) throw ApiError("invalid", "sha256 must be 64 lowercase hex chars");
    std::string safe = paths::sanitizeFileName(name);
    if (safe.empty()) throw ApiError("invalid", "unusable file name");
    if (active_.size() >= 8 && !active_.count(tid)) throw ApiError("busy", "too many concurrent uploads");
    auto root = resolveDestination(roots_, dest, true);
    if (!root) throw ApiError("permission", "destination not available");

    auto a = std::make_unique<Active>();
    a->tid = tid;
    a->safeName = safe;
    a->expectedSha = sha;
    a->size = size;
    a->createdMs = ms("created");
    a->modifiedMs = ms("modified");
    a->dir = *root;
    fs::path pd = partialDir(*root);
    a->partPath = pd / paths::fromUtf8(tid + ".orionpart");
    a->metaPath = pd / paths::fromUtf8(tid + ".json");
    a->hash = std::make_unique<crypto::Sha256>();

    // Resume only if the previous offer described exactly the same file.
    std::error_code ec;
    uint64_t existing = 0;
    if (fs::exists(a->partPath, ec) && fs::exists(a->metaPath, ec)) {
        std::ifstream mf(a->metaPath);
        json meta = json::parse(mf, nullptr, false);
        uint64_t have = fs::file_size(a->partPath, ec);
        if (!ec && meta.is_object() && meta.value("sha256", "") == sha && meta.value("size", (uint64_t)0) == size &&
            meta.value("name", "") == safe && have <= size && hashPrefix(a->partPath, have, *a->hash)) {
            existing = have;
        } else {
            a->hash = std::make_unique<crypto::Sha256>();
            fs::remove(a->partPath, ec);
        }
    }
    uint64_t needed = size - existing;
    auto sp = fs::space(*root, ec);
    if (!ec && sp.available < needed + 64ull * 1024 * 1024) throw ApiError("no_space", "not enough free disk space");

    {
        std::ofstream mf(a->metaPath, std::ios::trunc);
        mf << json{{"name", safe}, {"size", size}, {"sha256", sha}, {"dest", dest}}.dump();
        if (!mf) throw ApiError("io", "cannot write transfer metadata");
    }
    a->out.open(a->partPath, std::ios::binary | std::ios::in | std::ios::out | (existing ? std::ios::openmode(0) : std::ios::trunc));
    if (!a->out.is_open()) a->out.open(a->partPath, std::ios::binary | std::ios::out | std::ios::trunc);
    if (!a->out.is_open()) throw ApiError("io", "cannot create temporary file");
    a->out.seekp((std::streamoff)existing);
    a->offset = existing;
    active_[tid] = std::move(a);
    return json{{"t", "file.accept"}, {"tid", tid}, {"offset", existing}};
}

UploadReceiver::Active& UploadReceiver::get(const std::string& tid) {
    auto it = active_.find(tid);
    if (it == active_.end()) throw ApiError("not_found", "unknown transfer");
    return *it->second;
}

void UploadReceiver::chunk(const json& h, const Bytes& body) {
    auto& a = get(h.value("tid", std::string()));
    uint64_t off = h.value("offset", (uint64_t)UINT64_MAX);
    if (off != a.offset) throw ApiError("invalid", "unexpected offset");
    if (body.empty() || body.size() > kChunkSize || a.offset + body.size() > a.size) throw ApiError("invalid", "bad chunk size");
    a.out.write((const char*)body.data(), (std::streamsize)body.size());
    if (!a.out) {
        std::error_code ec;
        auto sp = fs::space(a.dir, ec);
        if (!ec && sp.available < 16ull * 1024 * 1024) throw ApiError("no_space", "the PC's disk is full; the partial file is kept for resume");
        throw ApiError("io", "write failed on the PC");
    }
    a.hash->update(body.data(), body.size());
    a.offset += body.size();
}

void UploadReceiver::discard(Active& a) {
    if (a.out.is_open()) a.out.close();
    std::error_code ec;
    fs::remove(a.partPath, ec);
    fs::remove(a.metaPath, ec);
}

json UploadReceiver::end(const json& h) {
    std::string tid = h.value("tid", std::string());
    auto& a = get(tid);
    if (a.offset != a.size) throw ApiError("invalid", "transfer incomplete");
    a.out.flush();
    if (!a.out) throw ApiError("io", "could not finish writing the file on the PC");
    a.out.close();
    std::string claimed = h.value("sha256", std::string());
    if (!claimed.empty() && !validSha(claimed)) throw ApiError("invalid", "sha256 must be 64 lowercase hex chars");
    if (a.expectedSha.empty()) a.expectedSha = claimed;
    if (a.expectedSha.empty()) throw ApiError("invalid", "sha256 required");
    std::string got = toHex(a.hash->finish());
    if (got != a.expectedSha || (!claimed.empty() && claimed != a.expectedSha)) {
        discard(a);
        active_.erase(tid);
        throw ApiError("checksum", "SHA-256 mismatch; file discarded");
    }
    // Atomic, non-clobbering move into place.
    fs::path dest;
    for (int attempt = 0; attempt < 20; attempt++) {
        dest = paths::uniqueDestination(a.dir, a.safeName);
        if (dest.empty()) break;
#if defined(_WIN32)
        if (MoveFileExW(a.partPath.c_str(), dest.c_str(), MOVEFILE_WRITE_THROUGH)) break;  // fails if dest exists
        if (GetLastError() != ERROR_ALREADY_EXISTS && GetLastError() != ERROR_FILE_EXISTS) {
            dest.clear();
            break;
        }
#else
        std::error_code ec;
        if (!fs::exists(dest)) {
            fs::rename(a.partPath, dest, ec);
            if (!ec) break;
            dest.clear();
            break;
        }
#endif
    }
    if (dest.empty()) throw ApiError("io", "could not move file into place");
    // Read the finished file back from disk and hash it again: proves the bytes that landed on
    // the SSD are the original, not just the bytes that went through the network.
    crypto::Sha256 disk;
    std::error_code ec;
    uint64_t onDisk = fs::file_size(dest, ec);
    if (ec || onDisk != a.size || !hashPrefix(dest, a.size, disk) || toHex(disk.finish()) != a.expectedSha) {
        fs::remove(dest, ec);
        fs::remove(a.metaPath, ec);
        active_.erase(tid);
        throw ApiError("checksum", "the saved copy did not verify on disk; file removed, send again");
    }
    if (times_ && (a.createdMs || a.modifiedMs)) times_(dest, a.createdMs, a.modifiedMs);
    fs::remove(a.metaPath, ec);
    json r{{"t", "file.done"}, {"tid", tid}, {"path", paths::toUtf8(dest)}, {"name", paths::toUtf8(dest.filename())},
           {"sha256", got}, {"size", a.size}, {"verifiedOnDisk", true}, {"folder", paths::toUtf8(a.dir.filename())}};
    active_.erase(tid);
    return r;
}

void UploadReceiver::cancel(const json& h) {
    std::string tid = h.value("tid", std::string());
    auto it = active_.find(tid);
    if (it != active_.end()) {
        discard(*it->second);
        active_.erase(it);
        return;
    }
    // Not active on this connection: remove any leftover partial with that id in every root.
    if (!validTransferId(tid)) return;
    for (const auto& key : destinationKeys()) {
        if (auto r = resolveDestination(roots_, key, false)) {
            std::error_code ec;
            fs::remove(*r / kPartialDirName / paths::fromUtf8(tid + ".orionpart"), ec);
            fs::remove(*r / kPartialDirName / paths::fromUtf8(tid + ".json"), ec);
        }
    }
}

bool sendFile(Stream& s, const fs::path& file, const std::string& tid, uint64_t offset, uint64_t maxBps,
              const std::atomic<bool>& cancel, std::string& err) {
    std::error_code ec;
    uint64_t size = fs::file_size(file, ec);
    if (ec) {
        err = "cannot stat file";
        return false;
    }
    if (offset > size) {
        err = "offset beyond end";
        return false;
    }
    std::ifstream in(file, std::ios::binary);
    if (!in) {
        err = "cannot open file";
        return false;
    }
    crypto::Sha256 h;
    if (offset && !hashPrefix(file, offset, h)) {
        err = "read error";
        return false;
    }
    in.seekg((std::streamoff)offset);
    std::vector<uint8_t> buf(kChunkSize);
    uint64_t pos = offset;
    uint64_t t0 = monotonicMs(), sentSinceT0 = 0;
    while (pos < size) {
        if (cancel) {
            err = "cancelled";
            return false;
        }
        size_t n = (size_t)std::min<uint64_t>(buf.size(), size - pos);
        in.read((char*)buf.data(), (std::streamsize)n);
        if ((size_t)in.gcount() != n) {
            err = "read error (file changed?)";
            return false;
        }
        h.update(buf.data(), n);
        if (!writeMessage(s, json{{"t", "file.data"}, {"tid", tid}, {"offset", pos}}, buf.data(), n)) {
            err = "connection lost";
            return false;
        }
        pos += n;
        sentSinceT0 += n;
        if (maxBps) {  // simple pacing so bulk data yields to interactive traffic
            uint64_t expectMs = sentSinceT0 * 1000 / maxBps;
            uint64_t el = monotonicMs() - t0;
            if (expectMs > el) std::this_thread::sleep_for(std::chrono::milliseconds(expectMs - el));
        }
    }
    return writeMessage(s, json{{"t", "file.eof"}, {"tid", tid}, {"size", size}, {"sha256", h.finishHex()}});
}

json listDirectory(const fs::path& dir, size_t maxEntries) {
    json entries = json::array();
    std::error_code ec;
    for (auto it = fs::directory_iterator(dir, fs::directory_options::skip_permission_denied, ec);
         !ec && it != fs::directory_iterator(); it.increment(ec)) {
        const auto& e = *it;
        std::string name = paths::toUtf8(e.path().filename());
        if (name.empty() || name[0] == '.' || name == kPartialDirName) continue;
        if (name != paths::sanitizeFileName(name)) continue;  // not addressable safely
        auto st = e.symlink_status(ec);
        if (ec || fs::is_symlink(st)) continue;
#if defined(_WIN32)
        DWORD attrs = GetFileAttributesW(e.path().c_str());
        if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & (FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_HIDDEN | FILE_ATTRIBUTE_SYSTEM)))
            continue;
#endif
        bool isDir = fs::is_directory(st);
        if (!isDir && !fs::is_regular_file(st)) continue;
        uint64_t size = isDir ? 0 : e.file_size(ec);
        auto mt = e.last_write_time(ec);
        int64_t mtime = 0;
        if (!ec) {
            // Portable conversion (clock_cast is missing in some standard libraries).
            auto sys = std::chrono::system_clock::now() +
                       std::chrono::duration_cast<std::chrono::system_clock::duration>(mt - fs::file_time_type::clock::now());
            mtime = std::chrono::duration_cast<std::chrono::milliseconds>(sys.time_since_epoch()).count();
        }
        entries.push_back({{"name", name}, {"dir", isDir}, {"size", size}, {"mtime", mtime}});
        if (entries.size() >= maxEntries) break;
    }
    return entries;
}

void cleanupStalePartials(const fs::path& root, int maxAgeHours) {
    std::error_code ec;
    fs::path pd = root / kPartialDirName;
    if (!fs::exists(pd, ec)) return;
    auto now = fs::file_time_type::clock::now();
    for (auto it = fs::directory_iterator(pd, ec); !ec && it != fs::directory_iterator(); it.increment(ec)) {
        auto mt = it->last_write_time(ec);
        if (!ec && now - mt > std::chrono::hours(maxAgeHours)) fs::remove(it->path(), ec);
    }
}

}  // namespace orion
