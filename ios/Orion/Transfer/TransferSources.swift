import Foundation
import Observation
import Photos

/// Sequential reader of a file's bytes. `read()` blocks (call it off the main thread) and returns
/// nil at the end.
protocol ByteReader: AnyObject {
    func read() throws -> Data?
    func close()
}

/// A document picked in the Files app (security-scoped URL), read in 1 MB pieces.
final class FileByteReader: ByteReader {
    private let fh: FileHandle
    private let url: URL
    private let scoped: Bool
    private let readSize: Int

    init(url: URL, securityScoped: Bool, readSize: Int = 1 << 20) throws {
        self.readSize = readSize
        let s = securityScoped && url.startAccessingSecurityScopedResource()
        do {
            fh = try FileHandle(forReadingFrom: url)
        } catch {
            if s { url.stopAccessingSecurityScopedResource() }
            throw error
        }
        self.url = url
        scoped = s
    }

    func read() throws -> Data? {
        guard let d = try fh.read(upToCount: readSize), !d.isEmpty else { return nil }
        return d
    }

    func close() {
        try? fh.close()
        if scoped { url.stopAccessingSecurityScopedResource() }
    }
}

/// Streams a Photos original (PHAssetResource) exactly as stored, downloading it from iCloud when
/// the iPhone only keeps an optimized copy. No temporary file: memory use is capped at ~16 MB by
/// making Photos wait while the network catches up.
final class PhotoResourceReader: ByteReader, @unchecked Sendable {
    private let cond = NSCondition()
    private var chunks: [Data] = []
    private var buffered = 0
    private var finished = false
    private var failure: Error?
    private var closed = false
    private var requestID: PHAssetResourceDataRequestID = 0
    private static let maxBuffered = 16 << 20

    init(resource: PHAssetResource, progress: @escaping (Double) -> Void) {
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true  // the user asked for the original: fetch it from iCloud if needed
        opts.progressHandler = progress
        requestID = PHAssetResourceManager.default().requestData(
            for: resource, options: opts,
            dataReceivedHandler: { [weak self] d in self?.push(d) },
            completionHandler: { [weak self] e in self?.finish(e) })
    }

    private func push(_ d: Data) {
        cond.lock()
        defer { cond.unlock() }
        // Back-pressure (Photos calls this on its own serial queue; never block the main thread).
        while buffered >= Self.maxBuffered && !closed && !Thread.isMainThread { cond.wait() }
        guard !closed else { return }
        chunks.append(d)
        buffered += d.count
        cond.broadcast()
    }

    private func finish(_ e: Error?) {
        cond.lock()
        finished = true
        failure = e
        cond.broadcast()
        cond.unlock()
    }

    func read() throws -> Data? {
        cond.lock()
        defer { cond.unlock() }
        while chunks.isEmpty && !finished && !closed { cond.wait() }
        if !chunks.isEmpty {
            let d = chunks.removeFirst()
            buffered -= d.count
            cond.broadcast()
            return d
        }
        if let failure { throw failure }
        return nil
    }

    func close() {
        cond.lock()
        let wasRunning = !finished && !closed
        closed = true
        chunks.removeAll()
        buffered = 0
        cond.broadcast()
        cond.unlock()
        if wasRunning { PHAssetResourceManager.default().cancelDataRequest(requestID) }
    }
}

/// Finished transfers, kept across app launches (newest first, last 1000).
@Observable
@MainActor
final class TransferHistory {
    struct Entry: Codable, Identifiable {
        var id = UUID()
        let name: String
        let size: Int64
        let toPC: Bool
        let folder: String   // "iPhone Videos" on the PC, "Received" on the iPhone
        let dest: String     // destination key, used for "Show on PC"
        let savedName: String
        let sha256: String
        let date: Date
    }

    private(set) var entries: [Entry] = []
    private let url: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("transfer-history.json")
    }()

    init() {
        if let d = try? Data(contentsOf: url), let e = try? JSONDecoder().decode([Entry].self, from: d) { entries = e }
    }

    func record(_ it: TransferManager.Item) {
        let e = Entry(name: it.savedName ?? it.name, size: it.size, toPC: it.direction == .toPC,
                      folder: it.direction == .toPC ? (it.savedFolder ?? it.dest) : "Received", dest: it.dest,
                      savedName: it.savedName ?? it.name, sha256: it.sha256 ?? "", date: Date())
        entries.insert(e, at: 0)
        if entries.count > 1000 { entries.removeLast(entries.count - 1000) }
        // Thousands of files finish in a batch: write the list at most every few seconds.
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            self.saveScheduled = false
            self.save()
        }
    }

    @ObservationIgnored private var saveScheduled = false

    func clear() {
        entries.removeAll()
        save()
    }

    private func save() {
        if let d = try? JSONEncoder().encode(entries) { try? d.write(to: url, options: .atomic) }
    }
}
