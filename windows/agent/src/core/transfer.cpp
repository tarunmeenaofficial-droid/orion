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

// Atomic, non-clobbering move of a finished partial into place: "name.ext", else "name (2).ext"...
static fs::path moveIntoPlace(const fs::path& part, const fs::path& dir, const std::string& safeName) {
    fs::path dest;
    for (int attempt = 0; attempt < 20; attempt++) {
        dest = paths::uniqueDestination(dir, safeName);
        if (dest.empty()) break;
#if defined(_WIN32)
        if (MoveFileExW(part.c_str(), dest.c_str(), MOVEFILE_WRITE_THROUGH)) return dest;  // fails if dest exists
        if (GetLastError() != ERROR_ALREADY_EXISTS && GetLastError() != ERROR_FILE_EXISTS) return {};
#else
        std::error_code ec;
        if (!fs::exists(dest)) {
            fs::rename(part, dest, ec);
            return ec ? fs::path() : dest;
        }
#endif
    }
    return {};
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
    fs::path dest = moveIntoPlace(a.partPath, a.dir, a.safeName);
    if (dest.empty()) throw ApiError("io", "could not move file into place");
    // Read the finished file back from disk and hash it again: proves the bytes that landed on
    // the SSD are the original, not just the bytes that went through the network. With
    // "deferVerify" the iPhone does this for the whole batch at the end instead (file.verify), so
    // the next file starts right away.
    bool deferVerify = h.value("deferVerify", false);
    crypto::Sha256 disk;
    std::error_code ec;
    uint64_t onDisk = fs::file_size(dest, ec);
    if (ec || onDisk != a.size || (!deferVerify && (!hashPrefix(dest, a.size, disk) || toHex(disk.finish()) != a.expectedSha))) {
        fs::remove(dest, ec);
        fs::remove(a.metaPath, ec);
        active_.erase(tid);
        throw ApiError("checksum", "the saved copy did not verify on disk; file removed, send again");
    }
    if (times_ && (a.createdMs || a.modifiedMs)) times_(dest, a.createdMs, a.modifiedMs);
    fs::remove(a.metaPath, ec);
    json r{{"t", "file.done"}, {"tid", tid}, {"path", paths::toUtf8(dest)}, {"name", paths::toUtf8(dest.filename())},
           {"sha256", got}, {"size", a.size}, {"verifiedOnDisk", !deferVerify}, {"folder", paths::toUtf8(a.dir.filename())}};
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

// ---------------------------------------------------------------- segmented uploads

std::shared_ptr<SegmentedUploads::Up> SegmentedUploads::find(const std::string& tid) {
    std::lock_guard<std::mutex> lk(mu_);
    auto it = ups_.find(tid);
    if (it == ups_.end()) throw ApiError("not_found", "unknown transfer (send it again)");
    return it->second;
}

size_t SegmentedUploads::activeCount() {
    std::lock_guard<std::mutex> lk(mu_);
    return ups_.size();
}

json SegmentedUploads::missingRanges(const Up& u) {
    // Compact [[first,last],...] block ranges so even a 20 GB file fits in one small header.
    json r = json::array();
    size_t n = u.have.size(), i = 0;
    while (i < n) {
        if (u.have[i]) { i++; continue; }
        size_t j = i;
        while (j + 1 < n && !u.have[j + 1]) j++;
        r.push_back(json::array({i, j}));
        i = j + 1;
    }
    return r;
}

json SegmentedUploads::open(const json& h) {
    std::string tid = h.value("tid", std::string());
    std::string name = h.value("name", std::string());
    std::string dest = h.value("dest", std::string("downloads"));
    auto ms = [&](const char* k) -> int64_t {
        if (!h.contains(k) || !h[k].is_number_integer()) return 0;
        int64_t v = h[k].get<int64_t>();
        return v > 0 && v < 32503680000000LL ? v : 0;
    };
    if (!validTransferId(tid)) throw ApiError("invalid", "bad transfer id");
    if (!h.contains("size") || !h["size"].is_number_unsigned()) throw ApiError("invalid", "size required");
    if (!h.contains("block") || !h["block"].is_number_unsigned()) throw ApiError("invalid", "block required");
    uint64_t size = h["size"].get<uint64_t>(), block = h["block"].get<uint64_t>();
    if (size == 0) throw ApiError("invalid", "empty files are sent normally");
    if (block < 64 * 1024 || block > kChunkSize) throw ApiError("invalid", "block size out of range");
    if (size / block > 4'000'000) throw ApiError("invalid", "too many blocks");
    std::string safe = paths::sanitizeFileName(name);
    if (safe.empty()) throw ApiError("invalid", "unusable file name");

    std::lock_guard<std::mutex> lk(mu_);
    uint64_t now = monotonicMs();
    // Forget uploads nobody touched for 6 hours (their partial files are cleaned up separately).
    for (auto it = ups_.begin(); it != ups_.end();) {
        if (it->first != tid && now - it->second->lastUseMs > 6ull * 3600 * 1000) {
            std::lock_guard<std::mutex> ul(it->second->mu);
            if (it->second->f.is_open()) it->second->f.close();
            it = ups_.erase(it);
        } else {
            ++it;
        }
    }
    auto ex = ups_.find(tid);
    if (ex != ups_.end()) {
        // Same transfer again (reconnect / second route): continue where it is.
        auto& u = *ex->second;
        std::lock_guard<std::mutex> ul(u.mu);
        if (u.size != size || u.block != block || u.safeName != safe) throw ApiError("invalid", "transfer id reused for another file");
        u.lastUseMs = now;
        return json{{"t", "file.seg.ready"}, {"tid", tid}, {"block", block}, {"missing", missingRanges(u)}};
    }
    if (ups_.size() >= 24) throw ApiError("busy", "too many concurrent uploads");
    auto root = resolveDestination(roots_, dest, true);
    if (!root) throw ApiError("permission", "destination not available");
    std::error_code ec;
    auto sp = fs::space(*root, ec);
    if (!ec && sp.available < size + 64ull * 1024 * 1024) throw ApiError("no_space", "not enough free disk space");

    auto u = std::make_shared<Up>();
    u->tid = tid;
    u->safeName = safe;
    u->dest = dest;
    u->dir = *root;
    u->part = partialDir(*root) / paths::fromUtf8(tid + ".seg.orionpart");
    u->size = size;
    u->block = block;
    u->createdMs = ms("created");
    u->modifiedMs = ms("modified");
    u->have.assign((size_t)((size + block - 1) / block), false);
    u->lastUseMs = now;
    { std::ofstream create(u->part, std::ios::binary | std::ios::trunc); }
    fs::resize_file(u->part, size, ec);  // full size up front: no fragmentation, blocks land in place
    if (ec) throw ApiError("io", "cannot create the file on the PC");
    u->f.open(u->part, std::ios::binary | std::ios::in | std::ios::out);
    if (!u->f.is_open()) throw ApiError("io", "cannot open temporary file");
    ups_[tid] = u;
    OLOGI("segmented upload %s: %s, %llu bytes in %zu blocks", tid.c_str(), safe.c_str(), (unsigned long long)size, u->have.size());
    return json{{"t", "file.seg.ready"}, {"tid", tid}, {"block", block}, {"missing", missingRanges(*u)}};
}

void SegmentedUploads::chunk(const json& h, const Bytes& body) {
    auto u = find(h.value("tid", std::string()));
    if (!h.contains("offset") || !h["offset"].is_number_unsigned()) throw ApiError("invalid", "offset required");
    uint64_t off = h["offset"].get<uint64_t>();
    std::lock_guard<std::mutex> ul(u->mu);
    if (u->finishing) throw ApiError("invalid", "transfer is finishing");
    if (off % u->block != 0 || off >= u->size) throw ApiError("invalid", "bad block offset");
    size_t idx = (size_t)(off / u->block);
    uint64_t want = std::min<uint64_t>(u->block, u->size - off);
    if (body.size() != want) throw ApiError("invalid", "bad block length");
    u->f.seekp((std::streamoff)off);
    u->f.write(reinterpret_cast<const char*>(body.data()), (std::streamsize)body.size());
    if (!u->f) throw ApiError("io", "could not write to the PC's disk");
    if (!u->have[idx]) {
        u->have[idx] = true;
        u->haveCount++;
    }
    u->lastUseMs = monotonicMs();
}

json SegmentedUploads::end(const json& h) {
    std::string tid = h.value("tid", std::string());
    std::string claimed = h.value("sha256", std::string());
    if (!validSha(claimed)) throw ApiError("invalid", "sha256 must be 64 lowercase hex chars");
    auto u = find(tid);
    std::unique_lock<std::mutex> ul(u->mu);
    if (u->haveCount != u->have.size()) {
        json r{{"t", "file.seg.incomplete"}, {"tid", tid}, {"missing", missingRanges(*u)}};
        return r;
    }
    u->finishing = true;
    u->f.flush();
    bool ok = (bool)u->f;
    u->f.close();
    auto drop = [&] {
        std::error_code ec;
        fs::remove(u->part, ec);
        ul.unlock();
        std::lock_guard<std::mutex> lk(mu_);
        ups_.erase(tid);
    };
    if (!ok) {
        drop();
        throw ApiError("io", "could not finish writing the file on the PC");
    }
    // Read the whole file back from disk: proves both the network bytes and what landed on the SSD.
    // With "deferVerify" this happens for the whole batch at the end (file.verify).
    bool deferVerify = h.value("deferVerify", false);
    crypto::Sha256 disk;
    std::error_code ec;
    if (fs::file_size(u->part, ec) != u->size || ec ||
        (!deferVerify && (!hashPrefix(u->part, u->size, disk) || toHex(disk.finish()) != claimed))) {
        drop();
        throw ApiError("checksum", "SHA-256 mismatch; file discarded");
    }
    fs::path dest = moveIntoPlace(u->part, u->dir, u->safeName);
    if (dest.empty()) {
        drop();
        throw ApiError("io", "could not move file into place");
    }
    if (times_ && (u->createdMs || u->modifiedMs)) times_(dest, u->createdMs, u->modifiedMs);
    json r{{"t", "file.done"}, {"tid", tid}, {"path", paths::toUtf8(dest)}, {"name", paths::toUtf8(dest.filename())},
           {"sha256", claimed}, {"size", u->size}, {"verifiedOnDisk", !deferVerify}, {"folder", paths::toUtf8(u->dir.filename())}};
    ul.unlock();
    std::lock_guard<std::mutex> lk(mu_);
    ups_.erase(tid);
    OLOGI("segmented upload %s verified (%s)", tid.c_str(), paths::toUtf8(dest.filename()).c_str());
    return r;
}

void SegmentedUploads::cancel(const json& h) {
    std::string tid = h.value("tid", std::string());
    std::shared_ptr<Up> u;
    {
        std::lock_guard<std::mutex> lk(mu_);
        auto it = ups_.find(tid);
        if (it == ups_.end()) return;
        u = it->second;
        ups_.erase(it);
    }
    std::lock_guard<std::mutex> ul(u->mu);
    if (u->f.is_open()) u->f.close();
    std::error_code ec;
    fs::remove(u->part, ec);
}

// ---------------------------------------------------------------- batch verification

json verifySavedFile(const RootResolver& roots, const json& h) {
    std::string dest = h.value("dest", std::string());
    std::string name = h.value("name", std::string());
    std::string sha = h.value("sha256", std::string());
    if (!validSha(sha)) throw ApiError("invalid", "sha256 must be 64 lowercase hex chars");
    if (!h.contains("size") || !h["size"].is_number_unsigned()) throw ApiError("invalid", "size required");
    uint64_t size = h["size"].get<uint64_t>();
    // Only a plain file name inside one of the destination folders: never a path.
    if (name.empty() || paths::sanitizeFileName(name) != name) throw ApiError("invalid", "bad file name");
    auto root = resolveDestination(roots, dest, false);
    if (!root) throw ApiError("not_found", "folder not found");
    fs::path p = *root / paths::fromUtf8(name);
    std::error_code ec;
    if (!fs::is_regular_file(p, ec)) return json{{"t", "ok"}, {"verified", false}, {"reason", "missing"}};
    uint64_t have = fs::file_size(p, ec);
    if (ec || have != size) return json{{"t", "ok"}, {"verified", false}, {"reason", "size"}};
    crypto::Sha256 hsh;
    if (!hashPrefix(p, size, hsh)) return json{{"t", "ok"}, {"verified", false}, {"reason", "unreadable"}};
    bool ok = toHex(hsh.finish()) == sha;
    return json{{"t", "ok"}, {"verified", ok}, {"reason", ok ? "" : "checksum"}};
}

json destinationSpace(const RootResolver& roots, const json& h) {
    auto root = resolveDestination(roots, h.value("dest", std::string("downloads")), true);
    if (!root) throw ApiError("permission", "destination not available");
    std::error_code ec;
    auto sp = fs::space(*root, ec);
    if (ec) throw ApiError("io", "could not read the free space");
    return json{{"t", "ok"}, {"free", (uint64_t)sp.available}, {"total", (uint64_t)sp.capacity}};
}

json filesPresent(const RootResolver& roots, const json& h) {
    if (!h.contains("files") || !h["files"].is_array()) throw ApiError("invalid", "files required");
    const json& files = h["files"];
    if (files.size() > 5000) throw ApiError("invalid", "at most 5000 files per request");
    json have = json::array(), names = json::array();
    auto root = resolveDestination(roots, h.value("dest", std::string("downloads")), false);
    for (const auto& f : files) {
        std::string found;
        if (root && f.is_object() && f.contains("size") && f["size"].is_number_unsigned()) {
            std::string name = f.value("name", std::string());
            uint64_t size = f["size"].get<uint64_t>();
            if (!name.empty() && paths::sanitizeFileName(name) == name) {
                auto same = [&](const std::string& n) {
                    std::error_code ec;
                    fs::path p = *root / paths::fromUtf8(n);
                    return fs::is_regular_file(p, ec) && !ec && fs::file_size(p, ec) == size && !ec;
                };
                if (same(name)) {
                    found = name;
                } else {
                    // Saved earlier under a numbered name because another file had taken the name.
                    std::string stem = name, ext;
                    size_t dot = name.rfind('.');
                    if (dot != std::string::npos && dot > 0) {
                        stem = name.substr(0, dot);
                        ext = name.substr(dot);
                    }
                    for (int i = 1; i <= 20 && found.empty(); i++) {
                        std::string n = stem + " (" + std::to_string(i) + ")" + ext;
                        if (same(n)) found = n;
                    }
                }
            }
        }
        have.push_back(!found.empty());
        names.push_back(found);
    }
    return json{{"t", "ok"}, {"have", have}, {"names", names}};
}

}  // namespace orion

