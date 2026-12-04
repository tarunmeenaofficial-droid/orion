import AVFoundation
import CryptoKit
import Foundation
import Observation
import Photos
import UIKit
import UserNotifications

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
        var viaBoth = false         // big file split over cable + Wi-Fi at the same time
        var claimed = false         // a transfer lane is working on it
        var pendingVerify = false   // sent; the PC checks it against the original (in the background, then at the end)
        var alreadyOnPC = false     // the same file (name and size) is already in the PC folder: skipped
        @ObservationIgnored var verifyClaimed = false
        @ObservationIgnored var prechecked = false
        // The library's own video file, looked up ahead of time so the next file starts instantly.
        @ObservationIgnored var directChecked = false
        @ObservationIgnored var directURL: URL?
        @ObservationIgnored var directAsset: AVAsset?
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
    /// A batch is being worked on (sending, waiting for the PC, or the final check).
    var isRunning: Bool { worker != nil }
    let history = TransferHistory()
    private var worker: Task<Void, Never>?
    /// Items of the current batch (for the one big progress bar).
    var batchIDs = Set<UUID>()
    /// Final verification progress (done, total) while it runs.
    var verifying: (done: Int, total: Int)?
    /// Whole-batch speed (bytes/s) over the last seconds.
    var batchRate: Double = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Set when the PC's disk can't hold the batch (checked before anything is sent).
    var spaceProblem: String?
    @ObservationIgnored private var lanesRunning = false
    @ObservationIgnored private var waitingSince: Date?
    /// The PC's address on the local network, found through the cable, so Wi-Fi can carry files at
    /// the same time as the cable even without a desktop session.
    @ObservationIgnored private var lanIP: String?
    /// Wi-Fi to the PC failed while the cable works: use only the cable for a minute.
    @ObservationIgnored private var wifiFailedAt: Date?
    @ObservationIgnored private var saveScheduled = false
    /// Items paused because a desktop stream was opened with "Pause transfer".
    @ObservationIgnored private var pausedForStream = Set<UUID>()
    @ObservationIgnored private var toldWaiting = false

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
                self.saveNow()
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

    /// Bytes of each asset's originals (what "Send" will move), for the picker's total.
    nonisolated static func originalSizes(_ identifiers: [String]) -> [String: Int64] {
        var out: [String: Int64] = [:]
        for o in originals(for: identifiers) { out[o.assetId, default: 0] += o.size }
        for id in identifiers where out[id] == nil { out[id] = 0 }
        return out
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
    final class DirectFile: @unchecked Sendable {
        let url: URL
        let asset: AVAsset  // kept alive while the file is read (it carries the read permission)
        init(url: URL, asset: AVAsset) {
            self.url = url
            self.asset = asset
        }
    }

    nonisolated static func directOriginal(assetId: String, resource: PHAssetResource, size: Int64) async -> DirectFile? {
        guard resource.type == .video,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil).firstObject else { return nil }
        let o = PHVideoRequestOptions()
        o.version = .original
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = false
        let found: DirectFile? = await withCheckedContinuation { cont in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: o) { av, _, _ in
                if let u = av as? AVURLAsset { cont.resume(returning: DirectFile(url: u.url, asset: u)) } else { cont.resume(returning: nil) }
            }
        }
        guard let found, found.url.isFileURL,
              found.url.lastPathComponent.caseInsensitiveCompare(resource.originalFilename) == .orderedSame,
              let s = try? found.url.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(s) == size,
              FileManager.default.isReadableFile(atPath: found.url.path) else { return nil }
        return found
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
        scheduleSave()
    }
    func clearFinished() {
        items.removeAll { item in
            switch item.status {
            case .done: return !item.pendingVerify
            case .cancelled, .failed: return true
            default: return false
            }
        }
        batchIDs = batchIDs.intersection(items.map(\.id))
        if items.isEmpty { spaceProblem = nil }
        saveNow()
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
        Self.askNotificationPermission()
        let queued = items.filter { $0.status == .queued }.map(\.id)
        if worker == nil && verifying == nil {
            // A new batch starts when the queue was idle; anything added while it runs joins it.
            if !(batchSummary?.active ?? false) { batchIDs = Set(queued) } else { batchIDs.formUnion(queued) }
        } else {
            batchIDs.formUnion(queued)
        }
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

    /// Files move in parallel "lanes". Lanes 0/3 prefer the USB cable, 1/4 Wi-Fi, 2/5 whichever
    /// exists, so with both connected the two routes work at the same time; while one file waits
    /// for Photos/iCloud others are already sending. Lanes 3-5 only take small files (< 32 MB):
    /// thousands of small videos don't wait behind one big one, and at most three big files share
    /// the links. Big files additionally split into blocks over both routes (see sendSegmented).
    private static let laneCount = 6

    private func runQueue() async {
        TransferKeepAlive.shared.start(streaming: SessionModel.shared.state == .streaming)  // keeps sending with the screen locked
        await precheck()  // skip what's already on the PC; make sure the rest fits
        lanesRunning = true
        let lan = Task { await self.discoverLAN() }
        Task { await self.runRateSampler() }
        let prefetch = Task { await self.runPrefetcher() }
        let verifier = Task { await self.runVerifier() }
        await withTaskGroup(of: Void.self) { g in
            for lane in 0..<Self.laneCount { g.addTask { await self.runLane(lane) } }
        }
        lanesRunning = false
        await lan.value
        await prefetch.value
        await verifier.value
        await verifyBatch()  // what the background check hasn't done yet, then the result
        TransferKeepAlive.shared.stop(streaming: SessionModel.shared.state == .streaming)
        saveNow()
        await SessionModel.shared.transferFinished()  // turbo transfer: picture comes back
        worker = nil
        endBackgroundTask()
        // Files added while the batch was being verified start right away. Without a cable or Wi-Fi
        // the batch waits quietly; connectionAvailable() continues it when the PC is back.
        if items.contains(where: { $0.status == .queued }) && (CableStatus.shared.available || wifiRouteIP() != nil) { kick() }
    }

    private func runLane(_ lane: Int) async {
        // One files connection per lane, reused for its whole share of the batch (no TLS handshake
        // per file); reopened after an error or when the cable comes or goes.
        var link: AgentClient?
        var linkCable = false
        var linkRequested = false
        defer { link?.close() }
        while true {
            let now = Date()
            let smallOnly = lane >= 3
            guard let it = items.first(where: {
                $0.status == .queued && !$0.claimed && ($0.retryAt ?? now) <= now &&
                    (!smallOnly || ($0.size > 0 && $0.size < Self.segmentMinimum))
            }) else {
                // Nothing to take: stop once nothing is queued any more (retries included).
                guard items.contains(where: { $0.status == .queued }) else { return }
                try? await Task.sleep(nanoseconds: 500_000_000)
                continue
            }
            it.claimed = true  // taken by this lane (no await between finding and claiming)
            defer { it.claimed = false }
            it.retryAt = nil
            it.note = nil
            await SessionModel.shared.transferStarted()  // turbo transfer: pause the picture first
            guard it.status == .queued else {  // cancelled/paused while the picture was pausing
                it.claimed = false
                continue
            }
            let cableUp = CableStatus.shared.available
            let wifiIP = wifiRouteIP()
            let wifiUp = wifiIP != nil
            // Lanes 0/3 → cable, 1/4 → Wi-Fi, 2/5 → cable if there, else Wi-Fi.
            let cable = cableUp && (lane % 3 != 1 || !wifiUp)
            guard let host = SessionModel.shared.host, cableUp || wifiUp else {
                // Not a failure: the batch waits for the cable or Wi-Fi (and continues by itself).
                it.claimed = false
                if waitForConnection(it) { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            if it.direction == .toPC, link == nil || link!.isClosed || linkRequested != cable {
                link?.close()
                link = nil
                do {
                    link = try await openFilesConnection(host, cable: cable, wifiIP: wifiIP, it)
                    linkCable = it.viaCable
                    linkRequested = cable
                    waitingSince = nil
                } catch {
                    // Can't reach the PC right now: wait without using up the file's retries.
                    it.claimed = false
                    if !cable && cableUp {
                        wifiFailedAt = Date()  // the Wi-Fi path doesn't work: lanes use the cable
                        lanIP = nil
                        continue
                    }
                    Log.warn("transfer: can't reach the PC (\(error.localizedDescription)); waiting")
                    if waitForConnection(it) { return }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    continue
                }
            }
            do {
                if it.direction == .toPC {
                    it.viaCable = linkCable
                    try await upload(it, link!)
                } else {
                    let client = try await openFilesConnection(host, cable: cable, wifiIP: wifiIP, it)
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
            if it.status == .done && it.verified { history.record(it) }  // deferred ones: after the batch check
            it.directAsset = nil  // releases the library file (looked up again if it's retried)
            it.directURL = nil
            it.directChecked = false
            scheduleSave()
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
            it.claimed = false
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
    private func openFilesConnection(_ host: SavedHost, cable: Bool, wifiIP: String?, _ it: Item) async throws -> AgentClient {
        let (c, viaCable) = try await Self.filesConnection(host, cable: cable, wifiIP: wifiIP)
        it.viaCable = viaCable
        return c
    }

    /// A dedicated files connection to the PC (cable first, then the session's Wi-Fi route).
    static func filesConnection(_ host: SavedHost, cable: Bool, wifiIP: String? = nil) async throws -> (AgentClient, Bool) {
        if cable {
            do {
                let c = try await AgentClient.connect(host: "127.0.0.1", port: Int(CableLink.localPort), fingerprint: host.agentFingerprint,
                                                      role: .files, timeout: 6)
                return (c, true)
            } catch {
                Log.warn("transfer: cable connection failed (\(error.localizedDescription)); using Wi-Fi")
            }
        }
        guard let ip = wifiIP ?? SessionModel.shared.route?.ip else {
            throw AgentError(code: "closed", message: "Not connected to the PC. Plug in the cable or connect over Wi-Fi.")
        }
        let c = try await AgentClient.connect(host: ip, port: host.agentPort, fingerprint: host.agentFingerprint, role: .files, timeout: 6)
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
        var segmentSource: (url: URL, scoped: Bool)?  // a real file we can read at any offset
        if let url = it.localURL {
            segmentSource = (url, it.securityScoped)
            let scoped = it.securityScoped
            size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            makeReader = { try FileByteReader(url: url, securityScoped: scoped, readSize: chunkBytes) }
        } else if let r = it.resource, let s = Self.resourceSize(r) {
            size = s
            let item = it
            if !it.directChecked, let id = it.assetId, let d = await Self.directOriginal(assetId: id, resource: r, size: s) {
                it.directURL = d.url
                it.directAsset = d.asset
            }
            it.directChecked = true
            if let url = it.directURL {
                segmentSource = (url, false)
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

        // Big file on disk + a PC that understands segments: blocks over every route at once.
        // (Not while a paced Wi-Fi transfer shares the link with the live picture: turbo off.)
        if let src = segmentSource, size >= Self.segmentMinimum, Self.supportsSegments(c), it.viaCable || paceBytesPerSecond == nil {
            let outcome = try await sendSegmented(it, c, src: src, size: size, offer: offer)
            finish(it, outcome, size: size)
            return
        }
        let accept = try await c.call("file.offer", offer)
        let startOffset = (accept["offset"] as? NSNumber)?.int64Value ?? 0
        it.transferred = startOffset
        it.status = .sending
        let tid = it.tid
        let flags = it.flags
        let pace = it.viaCable ? nil : paceBytesPerSecond  // the cable has its own bandwidth
        let deferVerify = Self.supportsVerify(c)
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
            // The PC compares the network bytes right away (free: hashed while receiving); the
            // read-back from its disk is done for the whole batch at the end (file.verify).
            var end: [String: Any] = ["tid": tid, "sha256": sha]
            if deferVerify { end["deferVerify"] = true }
            let reply = try await c.call("file.end", end, timeout: 300)
            return .done(sha: sha, reply: reply)
        }.value

        finish(it, outcome, size: size)
    }

    private func finish(_ it: Item, _ outcome: Outcome, size: Int64) {
        switch outcome {
        case .cancelled:
            it.status = .cancelled
        case .paused(let at):
            it.transferred = at
            it.status = .paused
        case .done(let sha, let done):
            it.sha256 = sha
            it.transferred = size
            it.resultPath = done["path"] as? String
            it.savedFolder = done["folder"] as? String
            it.savedName = done["name"] as? String
            it.prepProgress = nil
            let matches = (done["sha256"] as? String) == sha && ((done["size"] as? NSNumber)?.int64Value ?? -1) == size
            if !matches {
                it.status = .failed("Checksum mismatch")
            } else if done["verifiedOnDisk"] as? Bool ?? false {
                it.verified = true  // the PC already read it back from its disk
                it.status = .done
            } else {
                it.pendingVerify = true  // checked with the rest of the batch at the end
                it.status = .done
            }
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

// MARK: - Segmented transfer (one big file over cable + Wi-Fi at the same time)

extension TransferManager {
    /// Files at least this big are sent in blocks over all routes (smaller ones go whole, several at once).
    static let segmentMinimum: Int64 = 32 << 20
    static let segmentBlock = 4 << 20

    static func supportsVerify(_ c: AgentClient) -> Bool {
        (c.hello["caps"] as? [String])?.contains("verify") == true
    }

    static func supportsSegments(_ c: AgentClient) -> Bool {
        (c.hello["caps"] as? [String])?.contains("segments") == true
    }

    /// A second connection over the *other* route (Wi-Fi if `c` is the cable, and the other way round).
    private func otherRoute(_ viaCable: Bool) async -> AgentClient? {
        guard let host = SessionModel.shared.host else { return nil }
        if viaCable {
            guard let ip = wifiRouteIP() else { return nil }
            let c = try? await AgentClient.connect(host: ip, port: host.agentPort, fingerprint: host.agentFingerprint, role: .files, timeout: 4)
            if c == nil { wifiFailedAt = Date() }
            return c
        }
        guard CableStatus.shared.available else { return nil }
        return try? await AgentClient.connect(host: "127.0.0.1", port: Int(CableLink.localPort), fingerprint: host.agentFingerprint,
                                              role: .files, timeout: 4)
    }

    private func sendSegmented(_ it: Item, _ c: AgentClient, src: (url: URL, scoped: Bool), size: Int64,
                               offer: [String: Any]) async throws -> Outcome {
        let block = Self.segmentBlock
        var links = [c]
        let extra = await otherRoute(it.viaCable)
        if let extra { links.append(extra) }
        defer { extra?.close() }
        it.viaBoth = links.count > 1
        var open = offer
        open["block"] = block
        var reply = try await c.call("file.seg.open", open)
        var missing = Self.blocks(reply["missing"])
        let total = Int64((Int(size) + block - 1) / block)
        let alreadyThere = size - Self.bytes(of: missing, block: block, size: size)
        it.transferred = alreadyThere
        it.status = .sending
        Log.info("transfer \(it.name): \(total) blocks over \(links.count == 2 ? "cable + Wi-Fi" : (it.viaCable ? "cable" : "Wi-Fi"))")

        let scoped = src.scoped && src.url.startAccessingSecurityScopedResource()
        defer { if scoped { src.url.stopAccessingSecurityScopedResource() } }
        // Our SHA-256: a separate sequential read of the same file while the blocks are flying.
        let url = src.url
        let hashTask = Task.detached(priority: .userInitiated) { () throws -> String in try Self.sha256Cancellable(of: url) }
        defer { hashTask.cancel() }

        let flags = it.flags
        let tid = it.tid
        let item = it
        for _ in 0..<3 {  // a block lost with a dropped connection is simply sent again
            let result = try await Self.pumpBlocks(missing, links: links, url: url, size: size, block: block, tid: tid, flags: flags,
                                                   start: size - Self.bytes(of: missing, block: block, size: size)) { done, bps in
                Task { @MainActor in
                    item.transferred = done
                    if bps > 0 { item.bytesPerSecond = bps }
                }
            }
            if flags.cancel {
                _ = try? await c.call("file.seg.cancel", ["tid": tid])
                return .cancelled
            }
            if flags.pause { return .paused(item.transferred) }
            links = result.alive
            guard !links.isEmpty else { throw result.error ?? AgentError.closed }
            let sha = try await hashTask.value
            it.status = .verifying
            var end: [String: Any] = ["tid": tid, "sha256": sha]
            if Self.supportsVerify(c) { end["deferVerify"] = true }
            reply = try await links[0].call("file.seg.end", end, timeout: 600)
            if reply["t"] as? String == "file.done" { return .done(sha: sha, reply: reply) }
            missing = Self.blocks(reply["missing"])  // file.seg.incomplete: resend only what's missing
            it.status = .sending
            Log.warn("transfer \(it.name): \(missing.count) blocks missing after a dropped connection; resending")
        }
        throw AgentError(code: "incomplete", message: "Some parts didn't arrive. Retrying.")
    }

    /// Block indices from [[first,last],...] ranges.
    nonisolated static func blocks(_ v: Any?) -> [Int] {
        guard let ranges = v as? [[Int]] else { return [] }
        var out: [Int] = []
        for r in ranges where r.count == 2 && r[0] <= r[1] { out.append(contentsOf: r[0]...r[1]) }
        return out
    }

    nonisolated static func bytes(of blocks: [Int], block: Int, size: Int64) -> Int64 {
        blocks.reduce(Int64(0)) { $0 + min(Int64(block), size - Int64($1) * Int64(block)) }
    }

    /// Like sha256(of:), but stops when the transfer is cancelled (runs beside the block pumps).
    nonisolated static func sha256Cancellable(of url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var h = SHA256()
        while let d = try fh.read(upToCount: 8 << 20), !d.isEmpty {
            try Task.checkCancellation()
            h.update(data: d)
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Sends the given blocks over all links, two blocks in flight per link. A link that fails gives
    /// its block back to the others. Returns the links still working (and the last error).
    nonisolated static func pumpBlocks(_ indices: [Int], links: [AgentClient], url: URL, size: Int64, block: Int, tid: String,
                                       flags: Flags, start: Int64,
                                       progress: @escaping @Sendable (Int64, Double) -> Void) async throws -> (alive: [AgentClient], error: Error?) {
        let work = BlockQueue(indices, start: start)
        let t0 = Date()
        let dead = DeadLinks()
        await withTaskGroup(of: Void.self) { g in
            for (li, link) in links.enumerated() {
                for _ in 0..<2 {
                    g.addTask {
                        guard let fh = try? FileHandle(forReadingFrom: url) else { await dead.mark(li, AgentError(code: "io", message: "Can't read the file.")); return }
                        defer { try? fh.close() }
                        while !flags.cancel && !flags.pause, await !dead.isDead(li), let idx = await work.next() {
                            let off = Int64(idx) * Int64(block)
                            let len = Int(min(Int64(block), size - off))
                            do {
                                try fh.seek(toOffset: UInt64(off))
                                guard let data = try fh.read(upToCount: len), data.count == len else {
                                    throw AgentError(code: "invalid", message: "The file changed while sending.")
                                }
                                try await link.send("file.seg.chunk", ["tid": tid, "offset": off], body: data)
                                let done = await work.finished(len)
                                let el = Date().timeIntervalSince(t0)
                                progress(done, el > 0.25 ? Double(done - start) / el : 0)
                            } catch {
                                await work.giveBack(idx)
                                await dead.mark(li, error)
                                return
                            }
                        }
                    }
                }
            }
        }
        let alive = await links.enumerated().asyncFilter { await !dead.isDead($0.offset) }.map(\.element)
        let remaining = await work.remaining
        let lastError = await dead.lastError
        if remaining > 0 && !flags.cancel && !flags.pause && alive.isEmpty { return ([], lastError) }
        return (alive, lastError)
    }
}

/// Blocks still to send, shared by all senders.
actor BlockQueue {
    private var pending: [Int]
    private var doneBytes: Int64
    init(_ indices: [Int], start: Int64) {
        pending = indices.reversed()
        doneBytes = start
    }
    func next() -> Int? { pending.popLast() }
    func giveBack(_ i: Int) { pending.append(i) }
    func finished(_ n: Int) -> Int64 {
        doneBytes += Int64(n)
        return doneBytes
    }
    var remaining: Int { pending.count }
}

/// Links that failed during a segmented transfer.
actor DeadLinks {
    private var dead = Set<Int>()
    private(set) var lastError: Error?
    func mark(_ i: Int, _ e: Error) {
        dead.insert(i)
        lastError = e
    }
    func isDead(_ i: Int) -> Bool { dead.contains(i) }
}

extension Sequence {
    func asyncFilter(_ keep: (Element) async -> Bool) async -> [Element] {
        var out: [Element] = []
        for e in self where await keep(e) { out.append(e) }
        return out
    }
}

// MARK: - Batch: one progress bar for everything, one verification at the end

extension TransferManager {
    struct BatchSummary {
        var files = 0, finished = 0, failed = 0, skipped = 0, paused = 0
        var total: Int64 = 0, done: Int64 = 0
        var bytesPerSecond: Double = 0
        var viaCable = false, viaBoth = false
        var verified = 0, toVerify = 0
        var active: Bool { finished + failed < files }
        var fraction: Double { total > 0 ? min(Double(done) / Double(total), 1) : 0 }
        var secondsLeft: Int? { bytesPerSecond > 1 && total > done ? Int(Double(total - done) / bytesPerSecond) : nil }
    }

    /// Everything queued since the queue was last idle, added up like a browser download.
    var batchSummary: BatchSummary? {
        guard !batchIDs.isEmpty else { return nil }
        var s = BatchSummary()
        var anyMoving = false
        for it in items where batchIDs.contains(it.id) {
            if case .cancelled = it.status { continue }
            s.files += 1
            s.total += it.size
            switch it.status {
            case .done:
                s.finished += 1
                s.done += it.size
                if it.verified { s.verified += 1 }
                if it.pendingVerify { s.toVerify += 1 }
                if it.alreadyOnPC { s.skipped += 1 }
            case .failed:
                s.failed += 1
            case .paused:
                s.paused += 1
                s.done += min(it.transferred, it.size)
            default:
                s.done += min(it.transferred, it.size)
            }
            if [.sending, .receiving].contains(it.status) {
                anyMoving = true
                s.viaCable = s.viaCable || it.viaCable
                s.viaBoth = s.viaBoth || it.viaBoth
            }
        }
        guard s.files > 0 else { return nil }
        s.bytesPerSecond = anyMoving || lanesRunningNow ? batchRate : 0
        return s
    }

    var lanesRunningNow: Bool { worker != nil && verifying == nil }

    /// Batch speed over the last few seconds (what the bar shows), sampled once a second.
    func runRateSampler() async {
        var samples: [(t: Date, bytes: Int64)] = []
        while worker != nil {
            var moved: Int64 = 0
            for it in items where batchIDs.contains(it.id) && !it.alreadyOnPC {
                moved += it.status == .done ? it.size : min(it.transferred, it.size)
            }
            let now = Date()
            samples.append((now, moved))
            samples.removeAll { now.timeIntervalSince($0.t) > 6 }
            if let first = samples.first, now.timeIntervalSince(first.t) >= 1, moved >= first.bytes {
                let rate = Double(moved - first.bytes) / now.timeIntervalSince(first.t)
                batchRate = batchRate == 0 ? rate : batchRate * 0.6 + rate * 0.4
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        batchRate = 0
    }

    // MARK: Connection

    /// The Wi-Fi address of the PC for bulk transfers: the session's local route, or the address
    /// found through the cable. An internet route is used only when there's no cable.
    func wifiRouteIP() -> String? {
        if let f = wifiFailedAt, CableStatus.shared.available, Date().timeIntervalSince(f) < 60 { return nil }
        if let r = SessionModel.shared.route {
            if r.kind == .lan { return r.ip }
            if !CableStatus.shared.available { return r.ip }
        }
        return lanIP
    }

    /// No cable and no Wi-Fi: the item stays queued with a note. Returns true when the lane should
    /// stop (nothing reachable for 90 s); the batch continues by itself when the PC is back.
    func waitForConnection(_ it: Item) -> Bool {
        it.note = "Waiting for the PC: plug in the cable or connect over Wi-Fi."
        let since = waitingSince ?? Date()
        waitingSince = since
        let giveUp = Date().timeIntervalSince(since) > 90
        if giveUp && !toldWaiting {
            toldWaiting = true
            notify("Transfer is waiting for the PC", "Plug in the cable or connect to the same Wi-Fi. It continues by itself where it stopped.")
        }
        return giveUp
    }

    /// The cable or a desktop session just became available: continue an unfinished batch.
    func connectionAvailable() {
        guard worker == nil else { return }
        waitingSince = nil
        toldWaiting = false
        if items.contains(where: { $0.status == .queued || ($0.pendingVerify && $0.status == .done) }) {
            Log.info("transfer: PC reachable again; continuing the batch")
            kick()
        }
    }

    /// With the cable plugged in and no desktop session, find the PC on the local network so files
    /// also move over Wi-Fi at the same time (only private addresses that answer with the PC's pinned
    /// certificate are used).
    func discoverLAN() async {
        guard lanIP == nil, SessionModel.shared.route?.kind != .lan, CableStatus.shared.available,
              let host = SessionModel.shared.host,
              let pair = try? await Self.filesConnection(host, cable: true), pair.1 else { return }
        let c = pair.0
        let info = try? await c.call("host.info", timeout: 4)
        c.close()
        guard let addrs = info?["addresses"] as? [String] else { return }
        for ip in addrs where Self.isPrivateIPv4(ip) {
            if let t = try? await AgentClient.connect(host: ip, port: host.agentPort, fingerprint: host.agentFingerprint,
                                                      role: .files, timeout: 2) {
                t.close()
                lanIP = ip
                Log.info("transfer: Wi-Fi route to the PC at \(ip): files use cable + Wi-Fi together")
                return
            }
        }
        Log.info("transfer: no Wi-Fi route to the PC; cable only")
    }

    nonisolated static func isPrivateIPv4(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4, p.allSatisfy({ (0...255).contains($0) }) else { return false }
        return p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168)
    }

    // MARK: Before sending: skip what's there, check the space

    /// Files already in the PC folder (same name and size, also as "IMG_1 (1).MOV") are skipped, so
    /// a batch sent again only moves what's missing. Then the PC must have room for the rest.
    func precheck() async {
        let candidates = items.filter { batchIDs.contains($0.id) && $0.status == .queued && $0.direction == .toPC && !$0.prechecked }
        guard !candidates.isEmpty, let host = SessionModel.shared.host,
              CableStatus.shared.available || wifiRouteIP() != nil,
              let pair = try? await Self.filesConnection(host, cable: CableStatus.shared.available, wifiIP: wifiRouteIP()) else { return }
        let c = pair.0
        defer { c.close() }
        let caps = c.hello["caps"] as? [String] ?? []
        for it in candidates { it.prechecked = true }
        var skipped = 0
        if caps.contains("have") {
            let known = candidates.filter { $0.size > 0 }
            for (dest, group) in Dictionary(grouping: known, by: { $0.dest }) {
                var start = 0
                while start < group.count {
                    let part = Array(group[start..<min(start + 1000, group.count)])
                    start += 1000
                    let files: [[String: Any]] = part.map { ["name": $0.name, "size": $0.size] }
                    guard let r = try? await c.call("file.have", ["dest": dest, "files": files], timeout: 60),
                          let have = r["have"] as? [Bool], have.count == part.count else { continue }
                    let names = r["names"] as? [String] ?? []
                    for (i, it) in part.enumerated() where have[i] && it.status == .queued {
                        it.alreadyOnPC = true
                        it.status = .done
                        it.transferred = it.size
                        it.savedName = i < names.count && !names[i].isEmpty ? names[i] : it.name
                        it.savedFolder = Category(rawValue: dest)?.folderName
                        it.note = nil
                        skipped += 1
                    }
                }
            }
            if skipped > 0 { Log.info("transfer: \(skipped) files are already on the PC; skipped") }
        }
        spaceProblem = nil
        if caps.contains("space") {
            let rest = candidates.filter { $0.status == .queued }
            let need = rest.reduce(Int64(0)) { $0 + $1.size }
            if need > 0, let dest = rest.first?.dest,
               let r = try? await c.call("file.space", ["dest": dest]),
               let free = (r["free"] as? NSNumber)?.int64Value, free < need + (512 << 20) {
                let f = ByteCountFormatter()
                spaceProblem = "The PC needs \(f.string(fromByteCount: need)) free for these files but has \(f.string(fromByteCount: free)). " +
                    "Free up space on the PC, then tap Resume all."
                for it in rest { it.status = .paused }
                Log.warn("transfer: not enough space on the PC (\(need) needed, \(free) free)")
                notify("Not enough space on the PC", spaceProblem ?? "")
            }
        }
        scheduleSave()
    }

    /// Files of the batch still to send (waiting, moving or paused).
    var remainingCount: Int {
        items.filter { batchIDs.contains($0.id) && [.queued, .sending, .hashing, .paused].contains($0.status) }.count
    }

    /// Cancels everything not yet sent (e.g. the PC is full and you want to send other videos).
    /// Files already sent stay on the PC; partial files are removed there.
    func cancelRemaining() {
        var n = 0
        for it in items {
            switch it.status {
            case .queued, .paused, .sending, .hashing:
                it.flags.cancel = true
                if it.status == .queued || it.status == .paused { it.status = .cancelled }
                n += 1
            default: break
            }
        }
        spaceProblem = nil
        pausedForStream.removeAll()
        Log.info("transfer: cancelled \(n) files not sent yet")
        saveNow()
    }

    /// Resumes everything paused or failed in the list (e.g. after freeing space on the PC).
    func resumeAll() {
        spaceProblem = nil
        for it in items {
            switch it.status {
            case .paused, .failed:
                it.flags.pause = false
                it.flags.cancel = false
                it.autoRetries = 0
                it.retryAt = nil
                it.note = nil
                it.prechecked = false
                it.status = .queued
            default: break
            }
        }
        kick()
    }

    // MARK: Look ahead

    /// Looks up the library's own files for the next few videos while others are sending, so
    /// each one starts immediately instead of waiting for Photos.
    func runPrefetcher() async {
        while lanesRunning {
            // Fewer looked-up files while in the background: less memory, so iOS keeps Orion running.
            let window = UIApplication.shared.applicationState == .background ? 2 : 8
            var ready = 0
            var next: Item?
            for it in items where it.status == .queued && !it.claimed {
                if it.directChecked { ready += 1 } else if next == nil, it.assetId != nil, it.resource?.type == .video, it.localURL == nil {
                    next = it
                }
                if ready >= window { break }
            }
            guard ready < window, let it = next, let id = it.assetId, let r = it.resource else {
                try? await Task.sleep(nanoseconds: 400_000_000)
                continue
            }
            let d = await Self.directOriginal(assetId: id, resource: r, size: it.size)
            if !it.claimed && !it.directChecked {
                it.directURL = d?.url
                it.directAsset = d?.asset
                it.directChecked = true
            }
        }
    }

    // MARK: Verification

    /// Checks sent files on the PC while the rest of the batch is still moving (one small request
    /// per file on its own connection; the PC reads the file back and compares SHA-256), so at the
    /// end only the last few remain.
    func runVerifier() async {
        var link: AgentClient?
        defer { link?.close() }
        while true {
            guard let it = items.first(where: { $0.pendingVerify && $0.status == .done && !$0.verifyClaimed }) else {
                if !lanesRunning { return }
                try? await Task.sleep(nanoseconds: 800_000_000)
                continue
            }
            if link == nil || link!.isClosed {
                link?.close()
                link = nil
                guard let host = SessionModel.shared.host,
                      let pair = try? await Self.filesConnection(host, cable: CableStatus.shared.available, wifiIP: wifiRouteIP()) else {
                    if !lanesRunning { return }
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    continue
                }
                guard Self.supportsVerify(pair.0) else {
                    pair.0.close()
                    return
                }
                link = pair.0
            }
            if !(await verifyOne(it, link!)) {
                link?.close()
                link = nil
            }
        }
    }

    /// One file: true when the PC answered (verified or not), false on a connection problem.
    func verifyOne(_ it: Item, _ c: AgentClient) async -> Bool {
        guard let name = it.savedName, let sha = it.sha256 else {
            it.pendingVerify = false
            return true
        }
        it.verifyClaimed = true
        defer { it.verifyClaimed = false }
        do {
            let r = try await c.call("file.verify", ["dest": it.dest, "name": name, "sha256": sha, "size": it.size], timeout: 900)
            it.pendingVerify = false
            if r["verified"] as? Bool == true {
                it.verified = true
                it.note = nil
                history.record(it)
            } else {
                let why = r["reason"] as? String ?? ""
                it.status = .failed(why == "missing" ? "Not found on the PC any more. Send it again." : "The copy on the PC isn't identical. Send it again.")
                Log.warn("transfer verify \(name): \(why)")
            }
            scheduleSave()
            return true
        } catch {
            it.note = "Sent. Couldn't verify yet: \(error.localizedDescription)"
            return false
        }
    }

    /// The end of the batch: whatever the background check hasn't done yet, with its own progress.
    func verifyBatch() async {
        let pending = items.filter { $0.pendingVerify && $0.status == .done }
        guard !pending.isEmpty, let host = SessionModel.shared.host else {
            finishBatchLog()
            return
        }
        verifying = (0, pending.count)
        defer { verifying = nil }
        guard let pair = try? await Self.filesConnection(host, cable: CableStatus.shared.available, wifiIP: wifiRouteIP()) else {
            for it in pending { it.note = "Sent. Verification will run when the PC is reachable again." }
            return
        }
        let c = pair.0
        defer { c.close() }
        for (i, it) in pending.enumerated() {
            verifying = (i, pending.count)
            if !(await verifyOne(it, c)) { break }
        }
        finishBatchLog()
    }

    private func finishBatchLog() {
        guard let b = batchSummary, !b.active else { return }
        Log.info("transfer batch: \(b.files) files, \(b.verified) verified originals, \(b.skipped) already on the PC, \(b.failed) failed")
        let pc = SessionModel.shared.hostName
        if b.failed == 0 && b.toVerify == 0 && b.files > 0 {
            Haptics.success()
            notify("Transfer finished", "All \(b.files) originals are on \(pc)" + (b.verified > 0 ? ", verified." : "."))
        } else if b.failed > 0 {
            notify("Transfer finished with \(b.failed) problem\(b.failed == 1 ? "" : "s")",
                   "\(b.finished) of \(b.files) are on \(pc). Open Orion to send the rest again.")
        }
    }

    // MARK: Notifications (only when Orion isn't on screen)

    static func askNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func notify(_ title: String, _ body: String) {
        guard UIApplication.shared.applicationState != .active else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "orion.transfer.\(UUID().uuidString)", content: c, trigger: nil))
    }

    // MARK: A desktop stream opened during a batch

    /// "Pause transfer": everything waiting or moving pauses (partial files stay on the PC).
    func pauseForStream() {
        for it in items where it.direction == .toPC {
            switch it.status {
            case .queued, .sending, .hashing, .verifying:
                it.flags.pause = true
                if it.status == .queued && !it.claimed { it.status = .paused }
                pausedForStream.insert(it.id)
            default: break
            }
        }
        Log.info("transfer: \(pausedForStream.count) files paused while the desktop is open")
        scheduleSave()
    }

    /// Back on the hub: what "Pause transfer" stopped continues.
    func resumeAfterStream() {
        guard !pausedForStream.isEmpty else { return }
        for it in items where pausedForStream.contains(it.id) {
            it.flags.pause = false
            if it.status == .paused {
                it.retryAt = nil
                it.note = nil
                it.status = .queued
            }
        }
        Log.info("transfer: \(pausedForStream.count) paused files continue")
        pausedForStream.removeAll()
        kick()
    }

    // MARK: Saved queue (survives the app being closed)

    struct SavedItem: Codable {
        var tid: String, name: String, size: Int64, dest: String
        var assetId: String, resName: String, resType: Int
        var created: Int64, modified: Int64
        var state: String  // queued | paused | done | failed
        var verified: Bool, pendingVerify: Bool, alreadyOnPC: Bool
        var sha256: String?, savedName: String?, savedFolder: String?, failure: String?
    }

    static var queueFile: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("transfer-queue.json")
    }

    func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self.saveScheduled = false
            self.saveNow()
        }
    }

    /// Writes the photo-library part of the list. A batch that is completely done and verified
    /// isn't kept (it's in the history).
    func saveNow() {
        var out: [SavedItem] = []
        var unfinished = false
        for it in items where it.direction == .toPC {
            guard let id = it.assetId, let r = it.resource else { continue }
            let state: String
            var failure: String?
            switch it.status {
            case .cancelled: continue
            case .done: state = "done"
            case .failed(let m):
                state = "failed"
                failure = m
            case .paused: state = "paused"
            default: state = "queued"
            }
            if state != "done" || it.pendingVerify { unfinished = true }
            out.append(SavedItem(tid: it.tid, name: it.name, size: it.size, dest: it.dest, assetId: id, resName: r.originalFilename,
                                 resType: r.type.rawValue, created: it.createdMs, modified: it.modifiedMs, state: state,
                                 verified: it.verified, pendingVerify: it.pendingVerify, alreadyOnPC: it.alreadyOnPC,
                                 sha256: it.sha256, savedName: it.savedName, savedFolder: it.savedFolder, failure: failure))
        }
        let url = Self.queueFile
        guard unfinished, let data = try? JSONEncoder().encode(out) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// At launch: an unfinished batch comes back exactly as it was (sent files stay sent, partial
    /// files on the PC are resumed) and continues as soon as the PC is reachable.
    func restoreSaved() {
        guard items.isEmpty, let data = try? Data(contentsOf: Self.queueFile),
              let saved = try? JSONDecoder().decode([SavedItem].self, from: data), !saved.isEmpty else { return }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return }
        preparing += saved.count
        Task.detached(priority: .userInitiated) { [weak self] in
            let ids = Array(Set(saved.map(\.assetId)))
            var resources: [String: [PHAssetResource]] = [:]
            PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { a, _, _ in
                resources[a.localIdentifier] = PHAssetResource.assetResources(for: a)
            }
            let found = resources
            await MainActor.run {
                guard let self else { return }
                self.preparing -= saved.count
                var restored = Set<UUID>()
                for s in saved {
                    let it = Item(tid: s.tid, direction: .toPC, name: s.name, size: s.size)
                    it.dest = s.dest
                    it.assetId = s.assetId
                    it.createdMs = s.created
                    it.modifiedMs = s.modified
                    it.resource = found[s.assetId]?.first { $0.originalFilename == s.resName && $0.type.rawValue == s.resType }
                    it.verified = s.verified
                    it.pendingVerify = s.pendingVerify
                    it.alreadyOnPC = s.alreadyOnPC
                    it.sha256 = s.sha256
                    it.savedName = s.savedName
                    it.savedFolder = s.savedFolder
                    it.prechecked = true
                    switch s.state {
                    case "done":
                        it.status = .done
                        it.transferred = s.size
                    case "failed":
                        it.status = .failed(s.failure ?? "Failed")
                    case "paused":
                        it.status = .paused
                    default:
                        it.status = it.resource == nil ? .failed("No longer in Photos on this iPhone.") : .queued
                    }
                    if it.status != .done && it.resource == nil { it.status = .failed("No longer in Photos on this iPhone.") }
                    self.items.append(it)
                    restored.insert(it.id)
                }
                self.batchIDs = restored
                Log.info("transfer: restored an unfinished batch of \(saved.count) files")
                if CableStatus.shared.available || SessionModel.shared.route != nil { self.connectionAvailable() }
            }
        }
    }
}
