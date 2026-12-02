import AVFoundation
import CryptoKit
import Foundation
import Observation
import Photos
import UIKit

/// Byte-exact file transfer with the Orion Agent over a dedicated mTLS connection (separate
/// from control traffic). Nothing is reported as done before the SHA-256 computed on the iPhone
/// matches both what the PC received and the file read back from the PC's disk.
///
/// iPhone → PC is single-pass: the original is read once (straight from the Photos library or the
/// Files app, no temporary copy on the phone), hashed and sent at the same time; the checksum goes
/// with `file.end`. Interrupted transfers resume where the PC's partial file ends.
@Observable
@MainActor
final class TransferManager {
    enum Direction { case toPC, toPhone }
    enum Status: Equatable { case queued, hashing, sending, receiving, paused, verifying, done, failed(String), cancelled }
    /// What the user chose to send; decides the folder on the PC (inside Downloads).
    enum Category: String {
        case videos = "iphone-videos", images = "iphone-images", files = "iphone-files"
        var folderName: String {
            switch self {
            case .videos: return "iPhone Videos"
            case .images: return "iPhone Images"
            case .files: return "iPhone Files"
            }
        }
    }

    /// Pause/cancel requests, readable from the sending thread.
    final class Flags: @unchecked Sendable {
        private let lock = NSLock()
        private var _pause = false, _cancel = false
        var pause: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _pause }
            set { lock.lock(); _pause = newValue; lock.unlock() }
        }
        var cancel: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _cancel }
            set { lock.lock(); _cancel = newValue; lock.unlock() }
        }
    }

    @Observable
    final class Item: Identifiable {
        let id = UUID()
        let tid: String
        let direction: Direction
        let name: String
        var size: Int64
        var transferred: Int64 = 0
        var status: Status = .queued
        var bytesPerSecond: Double = 0
        var viaCable = false        // moving over the USB cable (no speed cap, Wi-Fi untouched)
        var resultPath: String?
        var verified = false
        var sha256: String?
        var note: String?           // e.g. "Connection lost – retrying in 8 s"
        // Source/destination on the phone.
        var localURL: URL?
        var securityScoped = false
        var cleanupAfter = false
        var remoteDir = "downloads"
        var remotePath = ""
        var dest = "downloads"
        var resource: PHAssetResource?  // photo-library original, streamed from Photos
        var assetId: String?
        var prepProgress: Double?   // iCloud download progress of the original
        var createdMs: Int64 = 0    // photo taken / file created (kept on the PC)
        var modifiedMs: Int64 = 0
        var savedFolder: String?    // "iPhone Videos" etc. as reported by the PC
        var savedName: String?      // final name on the PC ("IMG_1234 (1).HEIC" if the name was taken)
        var deletedFromPhone = false
        var autoRetries = 0
        var retryAt: Date?
        let flags = Flags()
        init(tid: String, direction: Direction, name: String, size: Int64) {
            self.tid = tid
            self.direction = direction
            self.name = name
            self.size = size
        }
        var progress: Double { size > 0 ? Double(transferred) / Double(size) : (status == .done ? 1 : 0) }
        var eta: TimeInterval? { bytesPerSecond > 0 ? Double(size - transferred) / bytesPerSecond : nil }
    }

    var items: [Item] = []
    /// A file is moving right now (not just queued or waiting for a retry).
    var isBusy: Bool { items.contains { [.sending, .receiving, .verifying, .hashing].contains($0.status) } }
    let history = TransferHistory()
    private var worker: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    static var receivedFolder: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Received", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    var doneCount: Int { items.filter { $0.status == .done }.count }
    var pendingCount: Int {
        items.filter {
            switch $0.status {
            case .queued, .hashing, .sending, .receiving, .verifying, .paused: return true
            default: return false
            }
        }.count
    }

    // MARK: Queueing

    /// Files from the Files app go to Downloads\iPhone Files, byte for byte, with their dates.
    func enqueueFiles(_ urls: [URL], scoped: Bool) {
        for u in urls {
            let scopedNow = scoped && u.startAccessingSecurityScopedResource()
            let v = try? u.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
            if scopedNow { u.stopAccessingSecurityScopedResource() }
            let it = Item(tid: Self.newTid(), direction: .toPC, name: u.lastPathComponent, size: Int64(v?.fileSize ?? 0))
            it.localURL = u
            it.securityScoped = scoped
            it.dest = Category.files.rawValue
            it.createdMs = Self.ms(v?.creationDate)
            it.modifiedMs = Self.ms(v?.contentModificationDate ?? v?.creationDate)
            items.append(it)
        }
        kick()
    }

    static func ms(_ d: Date?) -> Int64 { d.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0 }

    /// Queues the *original* resources of photo library assets: the exact HEIC / JPEG / DNG (ProRAW)
    /// / MOV (HEVC, ProRes, Dolby Vision, HDR) bytes the camera wrote, never a preview, thumbnail or
    /// "Most Compatible" conversion (those come from PHImageManager, which isn't used here). Full
    /// EXIF/GPS metadata and the original file name come along. A Live Photo's video goes with its
    /// picture (same name, .MOV); an edited photo sends the untouched original plus the edit as
    /// "(edited)". Videos → Downloads\iPhone Videos, photos → Downloads\iPhone Images.
    func enqueueAssets(_ identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        // Looking up thousands of originals ("Select All") takes a while: do it off the main thread
        // so the app never freezes, then add them to the queue in one go.
        preparing += identifiers.count
        Task.detached(priority: .userInitiated) { [weak self] in
            let found = Self.originals(for: identifiers)
            await MainActor.run {
                guard let self else { return }
                for o in found {
                    let it = Item(tid: Self.newTid(), direction: .toPC, name: o.name, size: o.size)
                    it.dest = o.category.rawValue
                    it.resource = o.resource
                    it.assetId = o.assetId
                    it.createdMs = o.created
                    it.modifiedMs = o.modified
                    self.items.append(it)
                }
                self.preparing -= identifiers.count
                Log.info("transfer: queued \(found.count) originals from \(identifiers.count) library items")
                self.kick()
            }
        }
    }

    /// Library items being looked up before they appear in the queue (Select All on a big library).
    var preparing = 0

    private struct Original: @unchecked Sendable {
        let resource: PHAssetResource
        let name: String
        let size: Int64
        let assetId: String
        let created: Int64
        let modified: Int64
        let category: Category
    }

    /// The original resources of the given assets, oldest first: the photo or video as stored, Live
    /// Photo video parts, and an edited version (if any) kept apart as "(edited)".
    nonisolated private static func originals(for identifiers: [String]) -> [Original] {
        func ms(_ d: Date?) -> Int64 { d.map { Int64(($0.timeIntervalSince1970 * 1000).rounded()) } ?? 0 }
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: opts)
        var out: [Original] = []
        assets.enumerateObjects { asset, _, _ in
            let category: Category = asset.mediaType == .video ? .videos : .images
            let taken = ms(asset.creationDate)
            for r in PHAssetResource.assetResources(for: asset) {
                var name = r.originalFilename
                var modified = taken
                switch r.type {
                case .photo, .video, .alternatePhoto, .pairedVideo:
                    break
                case .fullSizePhoto, .fullSizeVideo:  // the user's edit, kept apart from the untouched original
                    let n = r.originalFilename as NSString
                    name = "\(n.deletingPathExtension) (edited).\(n.pathExtension)"
                    modified = ms(asset.modificationDate) == 0 ? taken : ms(asset.modificationDate)
                default:
                    continue
                }
                out.append(Original(resource: r, name: name, size: resourceSize(r) ?? 0, assetId: asset.localIdentifier,
                                    created: taken, modified: modified, category: category))
            }
        }
        return out
    }

    /// Videos: the library's own file for the original, when it's provably the same bytes (same file
    /// name and size as the original resource) and already on the iPhone. Otherwise nil, and the
    /// resource is streamed through Photos (e.g. iCloud-only videos, slo-mo compositions).
    nonisolated static func directOriginalURL(assetId: String, resource: PHAssetResource, size: Int64) async -> URL? {
        guard resource.type == .video,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil).firstObject else { return nil }
        let o = PHVideoRequestOptions()
        o.version = .original
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = false
        let url: URL? = await withCheckedContinuation { cont in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: o) { av, _, _ in
                cont.resume(returning: (av as? AVURLAsset)?.url)
            }
        }
        guard let url, url.isFileURL,
              url.lastPathComponent.caseInsensitiveCompare(resource.originalFilename) == .orderedSame,
              let s = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(s) == size,
              FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        return url
    }

    /// Size of an original as recorded by Photos (also for originals that are only in iCloud).
    /// Not public API, so it's read defensively; without it the original is exported to a
    /// temporary file first.
    nonisolated static func resourceSize(_ r: PHAssetResource) -> Int64? {
        guard r.responds(to: NSSelectorFromString("fileSize")) else { return nil }
        if let n = r.value(forKey: "fileSize") as? NSNumber, n.int64Value > 0 { return n.int64Value }
        return nil
    }

    /// Fallback when the size isn't known up front: write the original to a temporary file.
    private func export(_ it: Item, _ r: PHAssetResource) async throws -> URL {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(it.tid).appendingPathComponent(it.name)
        try? FileManager.default.removeItem(at: tmp.deletingLastPathComponent())
        try FileManager.default.createDirectory(at: tmp.deletingLastPathComponent(), withIntermediateDirectories: true)
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true  // the user asked for the original: fetch it from iCloud if needed
        opts.progressHandler = { p in Task { @MainActor in it.prepProgress = p } }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: r, toFile: tmp, options: opts) { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        it.prepProgress = nil
        return tmp
    }

    /// Photo library items whose every original reached the PC and verified (SHA-256 on the wire
    /// and re-read from the PC's disk). Only these may be offered for deletion.
    var verifiedAssetIds: [String] {
        var ok: [String: Bool] = [:]
        for it in items {
            guard let id = it.assetId, !it.deletedFromPhone else { continue }
            ok[id] = (ok[id] ?? true) && it.status == .done && it.verified
        }
        return ok.filter(\.value).map(\.key).sorted()
    }

    /// Deletes verified originals from the iPhone, only when the user taps the button. iOS shows its
    /// own confirmation, and deleted items stay in Photos › Recently Deleted for 30 days.
    func deleteVerifiedFromPhotos() async throws -> Int {
        let ids = verifiedAssetIds
        guard !ids.isEmpty else { return 0 }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets)
        }
        for it in items {
            if let id = it.assetId, ids.contains(id) { it.deletedFromPhone = true }
        }
        Log.info("transfer: deleted \(ids.count) verified originals from the iPhone (Recently Deleted keeps them 30 days)")
        return ids.count
    }

    func enqueueDownload(dir: String, path: String, name: String, size: Int64) {
        let it = Item(tid: Self.newTid(), direction: .toPhone, name: name, size: size)
        it.remoteDir = dir
        it.remotePath = path
        items.append(it)
        kick()
    }

    func pause(_ it: Item) { it.flags.pause = true }
    func resume(_ it: Item) {
        it.flags.pause = false
        it.flags.cancel = false
        it.autoRetries = 0
        it.retryAt = nil
        it.note = nil
        switch it.status {
        case .paused, .failed: it.status = .queued
        default: break
        }
        kick()
    }
    func cancel(_ it: Item) {
        it.flags.cancel = true
        if it.status == .queued || it.status == .paused { it.status = .cancelled }
    }
    func clearFinished() {
        items.removeAll { item in
            switch item.status {
            case .done, .cancelled, .failed: return true
            default: return false
            }
        }
    }

    /// Opens the folder on the PC's screen (Explorer), with the file selected when given.
    func revealOnPC(dest: String, name: String?) async throws {
        if let agent = SessionModel.shared.agent {
            _ = try await agent.call("file.reveal", ["dir": dest, "path": name ?? ""])
            return
        }
        guard let host = SessionModel.shared.host else { throw AgentError.closed }
        let (c, _) = try await Self.filesConnection(host, cable: CableStatus.shared.available)  // cable-only use
        defer { c.close() }
        _ = try await c.call("file.reveal", ["dir": dest, "path": name ?? ""])
    }

    private static func newTid() -> String { "tid-" + UUID().uuidString.lowercased() }

    // MARK: Worker

    private func kick() {
        guard worker == nil else { return }
        // Keep going for a while if the iPhone is locked or the app is switched mid-transfer.
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "orion.transfer") { [weak self] in
                Task { @MainActor in self?.endBackgroundTask() }
            }
        }
        worker = Task { await runQueue() }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
        backgroundTask = .invalid
    }

    /// Network trouble is retried automatically (the PC keeps the partial file, so nothing is sent
    /// twice); a wrong checksum, a full disk or a missing file is not.
    private static func retryable(_ e: Error) -> Bool {
        if let a = e as? AgentError { return !["checksum", "no_space", "permission", "invalid", "not_found", "cancelled"].contains(a.code) }
        if (e as NSError).domain == PHPhotosErrorDomain { return (e as NSError).code == PHPhotosError.networkAccessRequired.rawValue }
        return true
    }

    private func runQueue() async {
        // One files connection is reused for a whole batch of uploads (thousands of photos would
        // otherwise pay a TLS handshake each); it's reopened after an error or when the cable comes/goes.
        var link: AgentClient?
        var linkCable = false
        var linkRequested = false  // cable was wanted when it was opened (it may have fallen back to Wi-Fi)
        defer {
            link?.close()
            worker = nil
            endBackgroundTask()
        }
        while true {
            let now = Date()
            guard let it = items.first(where: { $0.status == .queued && ($0.retryAt ?? now) <= now }) else {
                // Only items waiting for an automatic retry left: wait for the next one.
                guard items.contains(where: { $0.status == .queued }) else {
                    await SessionModel.shared.transferFinished()  // turbo transfer: picture comes back
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            it.retryAt = nil
            it.note = nil
            await SessionModel.shared.transferStarted()  // turbo transfer: pause the picture first
            guard it.status == .queued else { continue }  // cancelled/paused while the picture was pausing
            let cable = CableStatus.shared.available
            guard let host = SessionModel.shared.host, cable || SessionModel.shared.route != nil else {
                scheduleRetry(it, AgentError(code: "closed", message: "Not connected to the PC. Plug in the cable or connect over Wi-Fi."))
                continue
            }
            do {
                if it.direction == .toPC {
                    if let l = link, !l.isClosed, linkRequested == cable {
                        it.viaCable = linkCable
                    } else {
                        link?.close()
                        link = try await openFilesConnection(host, cable: cable, it)
                        linkCable = it.viaCable
                        linkRequested = cable
                    }
                    try await upload(it, link!)
                } else {
                    let client = try await openFilesConnection(host, cable: cable, it)
                    defer { client.close() }
                    try await download(it, client)
                }
            } catch {
                link?.close()
                link = nil
                if it.status != .paused && it.status != .cancelled {
                    if Self.retryable(error) && it.autoRetries < 6 { scheduleRetry(it, error) } else {
                        it.status = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                    }
                }
            }
            if it.status == .done { history.record(it) }
            // A temporary export (fallback path) is deleted once the transfer is finished or given up.
            if it.cleanupAfter, let u = it.localURL {
                switch it.status {
                case .done, .cancelled, .failed:
                    try? FileManager.default.removeItem(at: u.deletingLastPathComponent())
                    it.localURL = nil
                    it.cleanupAfter = false
                default: break
                }
            }
        }
    }

    private func scheduleRetry(_ it: Item, _ error: Error) {
        it.autoRetries += 1
        let delay = [2.0, 4, 8, 15, 30, 60][min(it.autoRetries - 1, 5)]
        it.retryAt = Date().addingTimeInterval(delay)
        it.status = .queued
        let why = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        it.note = "\(why) Retrying in \(Int(delay)) s (attempt \(it.autoRetries) of 6)…"
        Log.warn("transfer \(it.name): \(why); retry \(it.autoRetries) in \(Int(delay)) s")
    }

    /// While a desktop stream is running, cap bulk throughput so input, audio and video stay smooth.
    /// The files connection: through the USB cable when it's plugged in (fastest, doesn't touch
    /// Wi-Fi), else over the session's route. Same pinned TLS either way.
    private func openFilesConnection(_ host: SavedHost, cable: Bool, _ it: Item) async throws -> AgentClient {
        let (c, viaCable) = try await Self.filesConnection(host, cable: cable)
        it.viaCable = viaCable
        return c
    }

    /// A dedicated files connection to the PC (cable first, then the session's Wi-Fi route).
    static func filesConnection(_ host: SavedHost, cable: Bool) async throws -> (AgentClient, Bool) {
        if cable {
            do {
                let c = try await AgentClient.connect(host: "127.0.0.1", port: Int(CableLink.localPort), fingerprint: host.agentFingerprint,
                                                      role: .files, timeout: 6)
                return (c, true)
            } catch {
                Log.warn("transfer: cable connection failed (\(error.localizedDescription)); using Wi-Fi")
            }
        }
        guard let route = SessionModel.shared.route else {
            throw AgentError(code: "closed", message: "Not connected to the PC. Plug in the cable or connect over Wi-Fi.")
        }
        let c = try await AgentClient.connect(host: route.ip, port: host.agentPort, fingerprint: host.agentFingerprint, role: .files, timeout: 6)
        return (c, false)
    }

    private var paceBytesPerSecond: Double? {
        // No limit when the picture is paused for the transfer (turbo) or no stream is running.
        SessionModel.shared.state == .streaming && !SessionModel.shared.transferBoost
            ? (SessionModel.shared.route?.kind == .internet ? 2_000_000 : 25_000_000) : nil
    }

    private enum Outcome: @unchecked Sendable { case done(sha: String, reply: [String: Any]), paused(Int64), cancelled }

    private func upload(_ it: Item, _ c: AgentClient) async throws {
        let chunkBytes = it.viaCable ? 4 << 20 : 1 << 20  // bigger chunks on the cable: fewer round trips
        // Where the bytes come from.
        if it.resource != nil, Self.resourceSize(it.resource!) == nil, it.localURL == nil, let r = it.resource {
            it.status = .hashing
            it.localURL = try await export(it, r)  // size unknown: fall back to a temporary copy
            it.cleanupAfter = true
        }
        let size: Int64
        let makeReader: @Sendable () throws -> ByteReader
        if let url = it.localURL {
            let scoped = it.securityScoped
            size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            makeReader = { try FileByteReader(url: url, securityScoped: scoped, readSize: chunkBytes) }
        } else if let r = it.resource, let s = Self.resourceSize(r) {
            size = s
            let item = it
            if let id = it.assetId, let url = await Self.directOriginalURL(assetId: id, resource: r, size: s) {
                // The library's own file, read straight from storage: same bytes, much faster than
                // streaming it through Photos.
                makeReader = { try FileByteReader(url: url, securityScoped: false, readSize: chunkBytes) }
                Log.info("transfer: \(it.name) read directly from the library file")
            } else {
                makeReader = {
                    PhotoResourceReader(resource: r) { p in Task { @MainActor in item.prepProgress = p < 1 ? p : nil } }
                }
            }
        } else {
            throw AgentError(code: "invalid", message: "Nothing to send.")
        }
        it.size = size

        var offer: [String: Any] = ["tid": it.tid, "name": it.name, "size": size, "dest": it.dest]
        if it.createdMs > 0 { offer["created"] = it.createdMs }
        if it.modifiedMs > 0 { offer["modified"] = it.modifiedMs }
        let accept = try await c.call("file.offer", offer)
        let startOffset = (accept["offset"] as? NSNumber)?.int64Value ?? 0
        it.transferred = startOffset
        it.status = .sending
        let tid = it.tid
        let flags = it.flags
        let pace = it.viaCable ? nil : paceBytesPerSecond  // the cable has its own bandwidth
        let item = it

        // Read, hash and send off the main thread; the reader blocks while waiting for Photos/iCloud.
        let outcome: Outcome = try await Task.detached(priority: .userInitiated) { () async throws -> Outcome in
            let reader = try makeReader()
            defer { reader.close() }
            var hasher = SHA256()
            var buffer = Data()
            var eof = false
            func next(_ maxBytes: Int) throws -> Data? {
                while buffer.count < maxBytes && !eof {
                    if let d = try reader.read() {
                        if buffer.isEmpty && d.count == maxBytes { return d }  // common case: no copy
                        buffer.append(d)
                    } else { eof = true }
                }
                if buffer.isEmpty { return nil }
                let n = min(buffer.count, maxBytes)
                let chunk = buffer.prefix(n)
                buffer = buffer.count > n ? Data(buffer.dropFirst(n)) : Data()
                return Data(chunk)
            }
            // Resume: the PC already has `startOffset` bytes. Read them again locally only to hash.
            var pos: Int64 = 0
            while pos < startOffset {
                guard let d = try next(Int(min(Int64(1 << 20), startOffset - pos))) else { break }
                hasher.update(data: d)
                pos += Int64(d.count)
            }
            if pos != startOffset { throw AgentError(code: "invalid", message: "The file is shorter than expected.") }
            let t0 = Date()
            var lastUI = Date.distantPast
            while true {
                if flags.cancel {
                    _ = try? await c.call("file.cancel", ["tid": tid])
                    return .cancelled
                }
                if flags.pause { return .paused(pos) }  // the PC keeps the partial file for resume
                guard let chunk = try next(chunkBytes) else { break }
                if pos + Int64(chunk.count) > size { throw AgentError(code: "invalid", message: "The file changed while sending.") }
                try await c.send("file.chunk", ["tid": tid, "offset": pos], body: chunk)
                hasher.update(data: chunk)  // hashed while the previous chunk is still on the wire
                pos += Int64(chunk.count)
                let el = Date().timeIntervalSince(t0)
                if Date().timeIntervalSince(lastUI) > 0.2 || pos == size {
                    lastUI = Date()
                    let done = pos, bps = el > 0.25 ? Double(pos - startOffset) / el : 0
                    await MainActor.run {
                        item.transferred = done
                        if bps > 0 { item.bytesPerSecond = bps }
                    }
                }
                if let pace {
                    let expected = Double(pos - startOffset) / pace
                    if expected > el { try? await Task.sleep(nanoseconds: UInt64((expected - el) * 1e9)) }
                }
            }
            if pos != size { throw AgentError(code: "invalid", message: "The file changed while sending.") }
            let sha = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            await MainActor.run { item.status = .verifying }
            let reply = try await c.call("file.end", ["tid": tid, "sha256": sha], timeout: 300)
            return .done(sha: sha, reply: reply)
        }.value

        switch outcome {
        case .cancelled:
            it.status = .cancelled
        case .paused(let at):
            it.transferred = at
            it.status = .paused
        case .done(let sha, let done):
            it.sha256 = sha
            it.transferred = size
            // Verified twice on the PC: the network bytes, then the saved file read back from disk.
            it.verified = (done["sha256"] as? String) == sha && (done["verifiedOnDisk"] as? Bool ?? false) &&
                ((done["size"] as? NSNumber)?.int64Value ?? -1) == size
            it.resultPath = done["path"] as? String
            it.savedFolder = done["folder"] as? String
            it.savedName = done["name"] as? String
            it.prepProgress = nil
            it.status = it.verified ? .done : .failed("Checksum mismatch")
            if it.verified { Haptics.success() }
        }
    }

    private func download(_ it: Item, _ c: AgentClient) async throws {
        let partURL = Self.receivedFolder.appendingPathComponent(".\(it.tid).part")
        let have = Int64((try? partURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        if !FileManager.default.fileExists(atPath: partURL.path) { FileManager.default.createFile(atPath: partURL.path, contents: nil) }
        let out = try FileHandle(forWritingTo: partURL)
        defer { try? out.close() }
        try out.seekToEnd()
        var hasher = SHA256()
        if have > 0 { hasher = try Self.hasher(of: partURL, upTo: have) }
        it.transferred = have
        it.status = .receiving

        let stream = AsyncThrowingStream<(String, [String: Any], Data), Error> { cont in
            c.onEvent = { h, body in
                let t = h["t"] as? String ?? ""
                cont.yield((t, h, body))
                if t == "file.eof" { cont.finish() }
            }
            c.onClose = { err in cont.finish(throwing: err ?? AgentError.closed) }
        }
        let start = try await c.call("file.get", ["dir": it.remoteDir, "path": it.remotePath, "tid": it.tid, "offset": have,
                                                  "maxBps": (it.viaCable ? nil : paceBytesPerSecond).map { Int64($0) } ?? 0])
        it.size = (start["size"] as? NSNumber)?.int64Value ?? it.size
        let t0 = Date()
        var got = have
        var eofSha = ""
        for try await (t, h, body) in stream {
            if it.flags.cancel {
                c.close()
                try? FileManager.default.removeItem(at: partURL)
                it.status = .cancelled
                return
            }
            if t == "file.data" {
                guard (h["offset"] as? NSNumber)?.int64Value == got else { throw AgentError(code: "invalid", message: "Out-of-order data.") }
                try out.write(contentsOf: body)
                hasher.update(data: body)
                got += Int64(body.count)
                it.transferred = got
                it.bytesPerSecond = Double(got - have) / max(Date().timeIntervalSince(t0), 0.001)
            } else if t == "file.eof" {
                eofSha = h["sha256"] as? String ?? ""
            }
        }
        it.status = .verifying
        let mine = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard mine == eofSha, got == it.size else {
            try? FileManager.default.removeItem(at: partURL)
            throw AgentError(code: "checksum", message: "Checksum mismatch - file discarded.")
        }
        try out.synchronize()
        var dest = Self.receivedFolder.appendingPathComponent(it.name)
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            let base = (it.name as NSString).deletingPathExtension, ext = (it.name as NSString).pathExtension
            dest = Self.receivedFolder.appendingPathComponent("\(base) (\(n))\(ext.isEmpty ? "" : "." + ext)")
            n += 1
        }
        try FileManager.default.moveItem(at: partURL, to: dest)
        it.localURL = dest
        it.sha256 = mine
        it.savedName = dest.lastPathComponent
        it.verified = true
        it.status = .done
        Haptics.success()
    }

    func saveToPhotos(_ it: Item) async -> Bool {
        guard let url = it.localURL else { return false }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { return false }
        let isVideo = ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased())
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                let o = PHAssetResourceCreationOptions()
                o.originalFilename = it.name
                req.addResource(with: isVideo ? .video : .photo, fileURL: url, options: o)
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: Hashing (streamed, bounded memory)

    nonisolated static func sha256(of url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var h = SHA256()
        while let d = try fh.read(upToCount: 4 << 20), !d.isEmpty { h.update(data: d) }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func hasher(of url: URL, upTo: Int64) throws -> SHA256 {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var h = SHA256()
        var left = upTo
        while left > 0, let d = try fh.read(upToCount: Int(min(left, 4 << 20))), !d.isEmpty {
            h.update(data: d)
            left -= Int64(d.count)
        }
        return h
    }
}
