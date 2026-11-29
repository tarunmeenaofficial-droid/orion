import CryptoKit
import Foundation
import Observation
import Photos

/// Byte-exact file transfer with the Orion Agent over a dedicated mTLS connection (separate
/// from control traffic). Nothing is reported as done before the SHA-256 matches on the receiver.
@Observable
@MainActor
final class TransferManager {
    enum Direction { case toPC, toPhone }
    enum Status: Equatable { case queued, hashing, sending, receiving, paused, verifying, done, failed(String), cancelled }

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
        var resultPath: String?
        var verified = false
        var sha256: String?  // computed once, before connecting (large files can take a while)
        // Source/destination on the phone.
        var localURL: URL?
        var securityScoped = false
        var cleanupAfter = false
        var remoteDir = "downloads"
        var remotePath = ""
        var dest = "downloads"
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
    var destination = "downloads"
    private var worker: Task<Void, Never>?
    private var pauseRequested = Set<UUID>()
    private var cancelRequested = Set<UUID>()

    static var receivedFolder: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Received", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    // MARK: Queueing

    func enqueueFiles(_ urls: [URL], scoped: Bool) {
        for u in urls {
            let size = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            let it = Item(tid: Self.newTid(), direction: .toPC, name: u.lastPathComponent, size: size)
            it.localURL = u
            it.securityScoped = scoped
            it.dest = destination
            items.append(it)
        }
        kick()
    }

    /// Exports the *original* resources of photo library assets (HEIC/DNG/ProRes/MOV, Live Photo
    /// paired video, edited versions marked as such) to temp files, then queues them.
    func enqueueAssets(_ identifiers: [String], includeLivePhotoVideo: Bool = true) {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var resources: [(PHAssetResource, String)] = []
        assets.enumerateObjects { asset, _, _ in
            for r in PHAssetResource.assetResources(for: asset) {
                switch r.type {
                case .photo, .video, .alternatePhoto:
                    resources.append((r, r.originalFilename))
                case .pairedVideo where includeLivePhotoVideo:
                    resources.append((r, r.originalFilename))
                case .fullSizePhoto, .fullSizeVideo:  // the user's edited version, kept distinct from the original
                    let n = (r.originalFilename as NSString)
                    resources.append((r, "\(n.deletingPathExtension) (edited).\(n.pathExtension)"))
                default: break
                }
            }
        }
        for (r, name) in resources {
            let it = Item(tid: Self.newTid(), direction: .toPC, name: name, size: 0)  // real size known after export
            it.dest = r.type == .video || r.type == .pairedVideo || r.type == .fullSizeVideo ? "videos" : (destination == "downloads" ? "pictures" : destination)
            it.status = .queued
            items.append(it)
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(it.tid).appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: tmp.deletingLastPathComponent(), withIntermediateDirectories: true)
            it.status = .hashing
            let opts = PHAssetResourceRequestOptions()
            opts.isNetworkAccessAllowed = true  // iCloud originals are downloaded (user started this transfer)
            PHAssetResourceManager.default().writeData(for: r, toFile: tmp, options: opts) { [weak self] err in
                Task { @MainActor in
                    if let err {
                        it.status = .failed("Couldn't read the original: \(err.localizedDescription)")
                    } else {
                        it.localURL = tmp
                        it.cleanupAfter = true
                        it.size = (try? tmp.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? it.size
                        it.status = .queued
                        self?.kick()
                    }
                }
            }
        }
    }

    func enqueueDownload(dir: String, path: String, name: String, size: Int64) {
        let it = Item(tid: Self.newTid(), direction: .toPhone, name: name, size: size)
        it.remoteDir = dir
        it.remotePath = path
        items.append(it)
        kick()
    }

    func pause(_ it: Item) { pauseRequested.insert(it.id) }
    func resume(_ it: Item) {
        pauseRequested.remove(it.id)
        if it.status == .paused { it.status = .queued }
        kick()
    }
    func cancel(_ it: Item) {
        cancelRequested.insert(it.id)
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

    private static func newTid() -> String { "tid-" + UUID().uuidString.lowercased() }

    // MARK: Worker

    private func kick() {
        guard worker == nil else { return }
        worker = Task { await runQueue() }
    }

    private func runQueue() async {
        defer { worker = nil }
        while let it = items.first(where: { $0.status == .queued && $0.localURL != nil || $0.status == .queued && $0.direction == .toPhone }) {
            guard let host = SessionModel.shared.host, let route = SessionModel.shared.route else {
                it.status = .failed("Not connected to the PC.")
                continue
            }
            do {
                if it.direction == .toPC, it.sha256 == nil, let url = it.localURL {
                    it.status = .hashing
                    let scoped = it.securityScoped && url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    it.sha256 = try await Task.detached(priority: .utility) { try TransferManager.sha256(of: url) }.value
                }
                let client = try await AgentClient.connect(host: route.ip, port: host.agentPort, fingerprint: host.agentFingerprint,
                                                           role: .files, timeout: 6)
                defer { client.close() }
                if it.direction == .toPC { try await upload(it, client) } else { try await download(it, client) }
            } catch {
                if it.status != .paused && it.status != .cancelled {
                    it.status = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                }
            }
            if it.cleanupAfter, it.status == .done || it.status == .cancelled, let u = it.localURL {
                try? FileManager.default.removeItem(at: u.deletingLastPathComponent())
            }
        }
    }

    /// While a desktop stream is running, cap bulk throughput so input, audio and video stay smooth.
    private var paceBytesPerSecond: Double? {
        SessionModel.shared.state == .streaming ? (SessionModel.shared.route?.kind == .internet ? 2_000_000 : 25_000_000) : nil
    }

    private func upload(_ it: Item, _ c: AgentClient) async throws {
        guard let url = it.localURL else { return }
        if it.securityScoped { _ = url.startAccessingSecurityScopedResource() }
        defer { if it.securityScoped { url.stopAccessingSecurityScopedResource() } }
        guard let sha = it.sha256 else { throw AgentError(code: "invalid", message: "File not prepared.") }
        let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        it.size = size
        let accept = try await c.call("file.offer", ["tid": it.tid, "name": it.name, "size": size, "sha256": sha, "dest": it.dest])
        var offset = (accept["offset"] as? NSNumber)?.int64Value ?? 0
        it.transferred = offset
        it.status = .sending
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        let t0 = Date()
        let startOffset = offset
        while offset < size {
            if cancelRequested.contains(it.id) {
                _ = try? await c.call("file.cancel", ["tid": it.tid])
                it.status = .cancelled
                return
            }
            if pauseRequested.contains(it.id) {
                it.status = .paused  // the partial file stays on the PC; resume continues at its offset
                return
            }
            let chunk = try fh.read(upToCount: 1 << 20) ?? Data()
            if chunk.isEmpty { throw AgentError(code: "io", message: "The file changed while sending.") }
            try await c.send("file.chunk", ["tid": it.tid, "offset": offset], body: chunk)
            offset += Int64(chunk.count)
            it.transferred = offset
            let el = Date().timeIntervalSince(t0)
            if el > 0.25 { it.bytesPerSecond = Double(offset - startOffset) / el }
            if let pace = paceBytesPerSecond {
                let expected = Double(offset - startOffset) / pace
                if expected > el { try? await Task.sleep(nanoseconds: UInt64((expected - el) * 1e9)) }
            }
        }
        it.status = .verifying
        let done = try await c.call("file.end", ["tid": it.tid], timeout: 120)
        it.verified = (done["sha256"] as? String) == sha
        it.resultPath = done["path"] as? String
        it.status = it.verified ? .done : .failed("Checksum mismatch")
        if it.verified { Haptics.success() }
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
                                                  "maxBps": paceBytesPerSecond.map { Int64($0) } ?? 0])
        it.size = (start["size"] as? NSNumber)?.int64Value ?? it.size
        let t0 = Date()
        var got = have
        var eofSha = ""
        for try await (t, h, body) in stream {
            if cancelRequested.contains(it.id) {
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
