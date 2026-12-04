import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - File transfer

/// USB cable state at the top of Transfer: plugged in = transfers use the cable.
struct CableBanner: View {
    @Environment(SessionModel.self) private var session
    private var cable: CableStatus { CableStatus.shared }

    private var detail: String {
        guard cable.available else {
            // What the PC says (when it's reachable over Wi-Fi) tells what's wrong.
            if cable.pcService == false {
                return "The PC can't see iPhones over USB: open the Apple Devices app (or iTunes) on the PC once, or restart \"Apple Mobile Device Service\"."
            }
            if cable.pcSeesPhone == false {
                return "The PC doesn't see this iPhone on USB. Unlock the iPhone, tap Trust if asked, and try another cable or port."
            }
            if cable.pcSeesPhone == true {
                return "The PC sees the iPhone and is connecting… If this stays, close Orion on the iPhone (swipe up) and open it again."
            }
            return "Plug the iPhone into the PC for the fastest transfers. Without it, they use Wi-Fi."
        }
        let speed = cable.speedText
        return speed.isEmpty ? "Transfers go through the cable at full speed." : "Transfers go through the cable at full speed (\(speed))."
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: cable.available ? "cable.connector" : "cable.connector.slash")
                .font(.title2)
                .foregroundStyle(cable.available ? Color.green : Theme.muted)
                .frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(cable.available ? "USB cable connected" : "Cable not connected").font(.headline)
                Text(detail).font(.caption).foregroundStyle(Theme.muted)
                if cable.available && cable.linkMbps > 0 && cable.linkMbps < 1000 {
                    Text("Tip: a USB 3 (10 Gbit/s) cable and port make this up to 10× faster.")
                        .font(.caption2).foregroundStyle(Theme.muted)
                }
            }
        }
        .padding(.vertical, 4)
        .task(id: cable.available) { await session.refreshNetInfo() }
    }
}

/// The whole batch as one bar, like a browser download: "86 GB of 274 GB · 52 MB/s · 1 h 02 min left",
/// then the final check, then the result.
struct BatchProgressCard: View {
    @Environment(SessionModel.self) private var session
    var dark = false
    @State private var confirmCancel = false

    var body: some View {
        let t = session.transfers
        if let b = t.batchSummary {
            let fmt = ByteCountFormatter()
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title(b, t)).font(.headline)
                    Spacer()
                    Text("\(b.finished)/\(b.files) files").font(.caption.monospacedDigit()).foregroundStyle(muted)
                    if b.active {
                        Button { confirmCancel = true } label: {
                            Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(muted)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel the rest of this transfer")
                    }
                }
                if let problem = t.spaceProblem {
                    Text(problem).font(.caption).foregroundStyle(.orange)
                    HStack {
                        Button("Resume all") { t.resumeAll() }.buttonStyle(.bordered)
                        Button("Cancel these files", role: .destructive) { t.cancelRemaining() }.buttonStyle(.bordered)
                    }
                } else if let v = t.verifying {
                    ProgressView(value: Double(v.done), total: Double(max(v.total, 1))).tint(Color.green)
                    Text("Final check: each file on the PC compared with the iPhone's original (SHA-256)… \(v.done) of \(v.total)")
                        .font(.caption).foregroundStyle(muted)
                } else {
                    ProgressView(value: b.fraction).tint(b.failed > 0 && !b.active ? Color.orange : (b.active ? Color.accentColor : Color.green))
                    Text(detail(b, fmt)).font(.caption.monospacedDigit()).foregroundStyle(muted)
                }
                if b.verified > 0 || b.skipped > 0 {
                    Text(counts(b)).font(.caption2.monospacedDigit()).foregroundStyle(muted)
                }
                if !b.active && b.failed > 0 && t.spaceProblem == nil {
                    Button("Send the \(b.failed) failed again") { t.resumeAll() }.buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 4)
            .confirmationDialog("Cancel the rest of this transfer?", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Cancel \(t.remainingCount) files", role: .destructive) { t.cancelRemaining() }
                Button("Keep sending", role: .cancel) {}
            } message: {
                Text("Files already sent stay on the PC. You can then send other videos.")
            }
        }
    }

    private var muted: Color { dark ? .white.opacity(0.5) : Theme.muted }

    private func title(_ b: TransferManager.BatchSummary, _ t: TransferManager) -> String {
        if t.spaceProblem != nil { return "Not enough space on the PC" }
        if t.verifying != nil { return "Checking originals…" }
        if b.active { return b.paused > 0 && b.paused + b.finished + b.failed == b.files ? "Paused" : "Sending \(b.files) file\(b.files == 1 ? "" : "s")" }
        if b.failed > 0 { return "\(b.finished) done · \(b.failed) failed" }
        if b.toVerify > 0 { return "Sent · final check pending" }
        return b.skipped > 0 ? "✓ All \(b.files) originals are on the PC" : "✓ All \(b.files) originals sent and verified"
    }

    private func detail(_ b: TransferManager.BatchSummary, _ f: ByteCountFormatter) -> String {
        var s = "\(f.string(fromByteCount: b.done)) of \(f.string(fromByteCount: b.total))"
        guard b.active else { return s }
        if b.bytesPerSecond > 0 { s += String(format: " · %.1f MB/s", b.bytesPerSecond / 1_000_000) }
        if let left = b.secondsLeft { s += " · \(TransferRow.duration(TimeInterval(left))) left" }
        if b.viaBoth { s += " · cable + Wi-Fi" } else if b.viaCable { s += " · cable" }
        return s
    }

    private func counts(_ b: TransferManager.BatchSummary) -> String {
        var parts: [String] = []
        if b.verified > 0 { parts.append("\(b.verified) verified originals") }
        if b.skipped > 0 { parts.append("\(b.skipped) already on the PC (skipped)") }
        if b.toVerify > 0 { parts.append("\(b.toVerify) waiting for the check") }
        return parts.joined(separator: " · ")
    }
}

/// Every file of the list, with a filter (the main screen shows only what's moving and problems).
struct AllTransfersView: View {
    let transfers: TransferManager
    var onReveal: ((TransferManager.Item) -> Void)?
    @State private var filter = 0

    private var shown: [TransferManager.Item] {
        switch filter {
        case 1: return transfers.items.filter { ![.done, .cancelled].contains($0.status) && !isFailed($0) }
        case 2: return transfers.items.filter { $0.status == .done }
        case 3: return transfers.items.filter { isFailed($0) }
        default: return transfers.items
        }
    }

    private func isFailed(_ it: TransferManager.Item) -> Bool {
        if case .failed = it.status { return true }
        return false
    }

    var body: some View {
        List {
            Picker("Show", selection: $filter) {
                Text("All").tag(0)
                Text("To do").tag(1)
                Text("Done").tag(2)
                Text("Failed").tag(3)
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            ForEach(shown) { item in
                TransferRow(item: item, manager: transfers, onReveal: onReveal)
            }
        }
        .navigationTitle("All files (\(transfers.items.count))")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Transfer opened from the hub: no stream is running, so files get the cable, Wi-Fi and the PC.
struct TransferFocusView: View {
    @Environment(SessionModel.self) private var session
    var body: some View {
        NavigationStack {
            TransferView()
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { session.closeTransfer() } label: { Label("Hub", systemImage: "chevron.left") }
                            .accessibilityLabel("Back to hub")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Label("Stream off · full focus", systemImage: "circle.fill")
                            .labelStyle(.titleOnly)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.green)
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .background(Theme.green.opacity(0.12), in: Capsule())
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Theme.background)
        }
        .onAppear { Orientation.request(.portrait) }
    }
}

struct TransferView: View {
    @Environment(SessionModel.self) private var session
    @State private var picking: LibraryPicker.Kind?
    @State private var showFiles = false
    @State private var showBrowser = false
    @State private var deleting = false
    @State private var message: String?

    private var transfers: TransferManager { session.transfers }

    var body: some View {
        List {
            Section {
                CableBanner()
                BatchProgressCard()
                if transfers.preparing > 0 {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Finding the originals of \(transfers.preparing) items…").font(.subheadline).foregroundStyle(Theme.muted)
                    }
                }
            }
            Section {
                Button { picking = .videos } label: { SendRow(title: "Send videos", folder: "iPhone Videos", icon: "video.fill") }
                Button { picking = .photos } label: { SendRow(title: "Send photos", folder: "iPhone Images", icon: "photo.fill") }
                Button { showFiles = true } label: { SendRow(title: "Send files", folder: "iPhone Files", icon: "doc.fill") }
                Menu {
                    ForEach([TransferManager.Category.videos, .images, .files], id: \.rawValue) { c in
                        Button(c.folderName) { reveal(dest: c.rawValue, name: nil) }
                    }
                } label: {
                    Label("Open a folder on the PC", systemImage: "folder")
                }
            } header: { Text("iPhone → PC") } footer: {
                Text("Each arrives as the untouched original: same bytes, quality, metadata and file name as on this iPhone.")
            }
            Section {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 10) {
                        InfoLine(icon: "equal.square", text: "Exact bytes: HEIC / JPEG / ProRAW photos and HEVC / ProRes / Dolby Vision videos are copied as stored. No re-compression, no resizing, no conversion to JPEG or H.264.")
                        InfoLine(icon: "tag", text: "All metadata travels with it: camera, lens, settings, HDR, location (GPS) and the original name like IMG_1234.HEIC.")
                        InfoLine(icon: "calendar", text: "Dates kept: on the PC, \"Date created\" and \"Date modified\" are when the photo or video was taken, so folders sort correctly.")
                        InfoLine(icon: "livephoto", text: "Live Photos send the picture and its short video. Edited photos send the original and the edited copy, marked \"(edited)\".")
                        InfoLine(icon: "icloud.and.arrow.down", text: "With iCloud \"Optimize Storage\", the full original is downloaded from iCloud first; that needs internet and takes longer.")
                        InfoLine(icon: "checkmark.shield", text: "Verified: the PC reads every saved file back from its disk and its SHA-256 fingerprint must match the iPhone's original. This runs in the background while the rest is sending, so no file waits for it; the result is shown at the end.")
                        InfoLine(icon: "doc.on.doc", text: "Copy, not move: nothing is removed from this iPhone. Files that are already on the PC (same name and size) are skipped, so sending the same videos again only moves what's missing.")
                        InfoLine(icon: "lock.iphone", text: "Lock the iPhone or use other apps: the batch keeps going. If iOS still closes Orion, the batch continues where it stopped the next time you open it.")
                        InfoLine(icon: "lock", text: "Goes straight to your PC over the encrypted Orion connection; nothing passes through a cloud.")
                        InfoLine(icon: "play.rectangle", text: "On Windows, HEIC photos and HEVC videos open in the Photos app with Microsoft's HEIF/HEVC extensions, or in VLC (free).")
                    }
                    .font(.footnote)
                    .padding(.vertical, 4)
                } label: { Label("What \"original\" means", systemImage: "info.circle") }
            }
            Section {
                Toggle(isOn: Binding(get: { AppSettings.shared.turboTransfers }, set: { AppSettings.shared.turboTransfers = $0 })) {
                    Label("Turbo transfer", systemImage: "bolt.horizontal.circle")
                }
            } footer: {
                Text("While files move, the desktop picture pauses so they get the whole connection, and comes back by itself when they're done. Off: you keep the picture, transfers share the link (slower).")
            }
            Section {
                Button { showBrowser = true } label: { Label("Receive from PC", systemImage: "square.and.arrow.down") }
                NavigationLink {
                    TransferHistoryView(history: transfers.history) { dest, name in reveal(dest: dest, name: name) }
                } label: {
                    Label("Transfer history (\(transfers.history.entries.count))", systemImage: "clock.arrow.circlepath")
                }
            } header: { Text("PC → iPhone") }
            let verified = transfers.verifiedAssetIds.count
            if verified > 0 {
                Section {
                    Button(role: .destructive) { deleteVerified() } label: {
                        HStack {
                            Label("Delete \(verified) sent item\(verified == 1 ? "" : "s") from iPhone", systemImage: "trash")
                            Spacer()
                            if deleting { ProgressView() }
                        }
                    }
                    .disabled(deleting)
                } header: { Text("Free up iPhone space") } footer: {
                    Text("Only photos and videos whose originals reached the PC and verified are included. iOS asks you to confirm, and Photos keeps them in Recently Deleted for 30 days.")
                }
            }
            if !transfers.items.isEmpty {
                // Only what's moving and what needs attention: thousands of rows here would slow
                // the screen down; the full list is one tap away.
                let moving = transfers.items.filter { [.sending, .receiving, .verifying, .hashing].contains($0.status) }
                let failed = Array(transfers.items.filter { if case .failed = $0.status { return true } else { return false } }.prefix(50))
                Section {
                    ForEach(moving) { item in
                        TransferRow(item: item, manager: transfers) { done in reveal(dest: done.dest, name: done.savedName) }
                    }
                    ForEach(failed) { item in
                        TransferRow(item: item, manager: transfers) { done in reveal(dest: done.dest, name: done.savedName) }
                    }
                    NavigationLink {
                        AllTransfersView(transfers: transfers) { done in reveal(dest: done.dest, name: done.savedName) }
                    } label: {
                        Label("All files (\(transfers.items.count))", systemImage: "list.bullet")
                    }
                } header: {
                    HStack {
                        Text(moving.isEmpty ? "Transfers" : "Moving now")
                        Spacer()
                        Button("Clear finished") { transfers.clearFinished() }.font(.caption)
                    }
                }
            }
        }
        .navigationTitle("File transfer")
        .sheet(item: $picking) { kind in
            NavigationStack {
                LibraryPicker(kind: kind) { ids in
                    transfers.enqueueAssets(ids)
                    message = nil
                }
            }
        }
        .sheet(isPresented: $showFiles) {
            DocumentPicker { urls in transfers.enqueueFiles(urls, scoped: true) }
        }
        .sheet(isPresented: $showBrowser) { RemoteBrowser(dir: "downloads", path: "") }
        .alert("File transfer", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(message ?? "") }
    }

    private func reveal(dest: String, name: String?) {
        Task {
            do { try await transfers.revealOnPC(dest: dest, name: name) } catch {
                message = "Couldn't open it on the PC: \(error.localizedDescription)"
            }
        }
    }

    private func deleteVerified() {
        deleting = true
        Task {
            do {
                let n = try await transfers.deleteVerifiedFromPhotos()
                message = "\(n) item\(n == 1 ? "" : "s") moved to Recently Deleted in Photos (kept 30 days)."
            } catch {
                // Declining iOS's confirmation lands here too: nothing was deleted.
                message = "Nothing was deleted. \(error.localizedDescription)"
            }
            deleting = false
        }
    }
}

private struct SendRow: View {
    let title: String
    let folder: String
    let icon: String
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title3).frame(width: 30).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(Theme.text)
                Text("PC: Downloads › \(folder)").font(.caption).foregroundStyle(Theme.muted)
            }
        }
        .frame(minHeight: 44)
    }
}

private struct InfoLine: View {
    let icon: String
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(Theme.accent)
            Text(text).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct TransferRow: View {
    @Bindable var item: TransferManager.Item
    let manager: TransferManager
    var onReveal: ((TransferManager.Item) -> Void)?
    @State private var saved = false
    init(item: TransferManager.Item, manager: TransferManager, onReveal: ((TransferManager.Item) -> Void)? = nil) {
        self.item = item
        self.manager = manager
        self.onReveal = onReveal
    }

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t.rounded())
        if s < 60 { return "\(s) s" }
        if s < 3600 { return "\(s / 60) min \(s % 60) s" }
        return "\(s / 3600) h \(s % 3600 / 60) min"
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title2).frame(width: 34).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).lineLimit(1).foregroundStyle(Theme.text)
                Text(subtitle).font(.caption).foregroundStyle(Theme.muted).monospacedDigit()
                if let note = item.note, item.status == .queued {
                    Text(note).font(.caption2).foregroundStyle(.orange)
                }
                if [.sending, .receiving, .verifying, .paused].contains(item.status) {
                    ProgressView(value: item.progress).tint(Theme.accent)
                }
            }
            Spacer()
            trailing
        }
        .padding(.vertical, 4)
        .listRowBackground(Theme.surface)
    }

    private var icon: String {
        let ext = (item.name as NSString).pathExtension.lowercased()
        if ["mov", "mp4", "m4v"].contains(ext) { return "video" }
        if ["heic", "jpg", "jpeg", "png", "dng"].contains(ext) { return "photo" }
        if ext == "pdf" { return "doc.richtext" }
        return "doc"
    }

    private var subtitle: String {
        let f = ByteCountFormatter()
        let size = f.string(fromByteCount: item.size)
        let dir = item.direction == .toPC ? "iPhone → PC" : "PC → iPhone"
        switch item.status {
        case .queued: return "\(dir) · \(size) · \(item.retryAt == nil ? "queued" : "waiting to retry")"
        case .hashing:
            if let p = item.prepProgress { return "Getting original from iCloud… \(Int(p * 100))%" }
            return "\(dir) · preparing original…"
        case .sending, .receiving:
            if let p = item.prepProgress { return "Getting original from iCloud… \(Int(p * 100))%" }
            let pct = Int((item.progress * 100).rounded(.down))
            let speed = item.bytesPerSecond > 0 ? " · " + f.string(fromByteCount: Int64(item.bytesPerSecond)) + "/s" : ""
            let eta = item.eta.map { " · \(TransferRow.duration($0)) left" } ?? ""
            return "\(pct)% · \(f.string(fromByteCount: item.transferred)) of \(size)\(speed)\(eta)\(item.viaBoth ? " · cable + Wi-Fi" : (item.viaCable ? " · cable" : ""))"
        case .paused: return "Paused · \(f.string(fromByteCount: item.transferred)) of \(size)"
        case .verifying: return "Finishing on the PC…"
        case .done:
            let place = item.savedFolder.map { " · Downloads › \($0)" } ?? ""
            let check = item.alreadyOnPC ? "already on the PC (skipped)"
                : (item.verified ? "verified original" : (item.pendingVerify ? "sent · being checked" : "sent"))
            return "\(size)\(place) · \(check)\(item.deletedFromPhone ? " · removed from iPhone" : "")"
        case .failed(let m): return m
        case .cancelled: return "Cancelled"
        }
    }

    @ViewBuilder private var trailing: some View {
        switch item.status {
        case .sending:
            Button { manager.pause(item) } label: { Image(systemName: "pause.circle") }.buttonStyle(.borderless).accessibilityLabel("Pause")
            Button { manager.cancel(item) } label: { Image(systemName: "xmark.circle") }.buttonStyle(.borderless).accessibilityLabel("Cancel")
        case .receiving, .queued:
            Button { manager.cancel(item) } label: { Image(systemName: "xmark.circle") }.buttonStyle(.borderless).accessibilityLabel("Cancel")
        case .paused, .failed:
            if item.direction == .toPC, item.localURL != nil || item.resource != nil {
                Button { manager.resume(item) } label: { Image(systemName: "arrow.clockwise.circle") }.buttonStyle(.borderless)
                    .accessibilityLabel("Resume")
            }
        case .done:
            if item.direction == .toPhone, ["mov", "mp4", "heic", "jpg", "jpeg", "png", "dng"].contains((item.name as NSString).pathExtension.lowercased()) {
                Button(saved ? "Saved" : "Save to Photos") { Task { saved = await manager.saveToPhotos(item) } }
                    .font(.caption).buttonStyle(.bordered).disabled(saved)
            } else if item.direction == .toPC, let onReveal {
                Button { onReveal(item) } label: {
                    Label("Show on PC", systemImage: item.verified ? "checkmark.seal.fill" : "checkmark.circle")
                        .labelStyle(.iconOnly).foregroundStyle(item.verified ? Theme.green : Theme.muted)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Verified. Show on PC")
            } else {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.green).accessibilityLabel("Verified")
            }
        default:
            EmptyView()
        }
    }
}

struct DocumentPicker: UIViewControllerRepresentable {
    var onPick: ([URL]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        // asCopy: false + security-scoped access: multi-GB files are streamed, never duplicated.
        let p = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: false)
        p.allowsMultipleSelection = true
        p.delegate = context.coordinator
        return p
    }
    func updateUIViewController(_ vc: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(_ f: @escaping ([URL]) -> Void) { onPick = f }
        func documentPicker(_ c: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { onPick(urls) }
    }
}

/// Browses the PC's user folders (read-only listing through the agent) and queues downloads.
struct RemoteBrowser: View {
    @Environment(SessionModel.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State var dir: String
    @State var path: String
    @State private var entries: [[String: Any]] = []
    @State private var loading = true
    @State private var error: String?
    init(dir: String, path: String) {
        _dir = State(initialValue: dir)
        _path = State(initialValue: path)
    }

    var body: some View {
        NavigationStack {
            List {
                if path.isEmpty {
                    Picker("Folder", selection: $dir) {
                        Text("Downloads").tag("downloads")
                        Text("Documents").tag("documents")
                        Text("Pictures").tag("pictures")
                        Text("Videos").tag("videos")
                        Text("Desktop").tag("desktop")
                    }
                } else {
                    Button { path = (path as NSString).deletingLastPathComponent } label: { Label("Up", systemImage: "arrow.up") }
                }
                if loading { ProgressView() }
                if let error { Text(error).foregroundStyle(Theme.red) }
                ForEach(entries.indices, id: \.self) { i in
                    let e = entries[i]
                    let name = e["name"] as? String ?? "?"
                    let isDir = e["dir"] as? Bool ?? false
                    let size = (e["size"] as? NSNumber)?.int64Value ?? 0
                    Button {
                        let child = path.isEmpty ? name : "\(path)/\(name)"
                        if isDir { path = child } else {
                            session.transfers.enqueueDownload(dir: dir, path: child, name: name, size: size)
                            dismiss()
                        }
                    } label: {
                        HStack {
                            Image(systemName: isDir ? "folder" : "doc")
                            Text(name).lineLimit(1)
                            Spacer()
                            if !isDir { Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)).font(.caption).foregroundStyle(Theme.muted) }
                        }
                    }
                }
            }
            .navigationTitle(path.isEmpty ? "Receive from PC" : (path as NSString).lastPathComponent)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .task(id: "\(dir)/\(path)") { await load() }
        }
    }

    private func load() async {
        loading = true
        error = nil
        defer { loading = false }
        guard let host = session.host else {
            error = "Not connected."
            return
        }
        do {
            let (c, _) = try await TransferManager.filesConnection(host, cable: CableStatus.shared.available)
            defer { c.close() }
            let r = try await c.call("file.list", ["dir": dir, "path": path])
            entries = (r["entries"] as? [[String: Any]] ?? []).sorted {
                (($0["dir"] as? Bool ?? false) ? 0 : 1, $0["name"] as? String ?? "") < (($1["dir"] as? Bool ?? false) ? 0 : 1, $1["name"] as? String ?? "")
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    var embedded = false
    init(embedded: Bool = false) { self.embedded = embedded }
    @Environment(SessionModel.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var settings = AppSettings.shared
    @State private var devices: [[String: Any]] = []
    @State private var confirmForget = false
    @State private var tailscale = ""
    @State private var encoderError: String?

    var body: some View {
        let content = Form {
            Section("Connection") {
                Toggle("Auto-connect on launch", isOn: $settings.autoConnect)
                Picker("Route", selection: $settings.routePreference) {
                    ForEach(RoutePreference.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Reconnect after I disconnect", isOn: $settings.reconnectAfterManualDisconnect)
                TextField("Tailscale name or 100.x address", text: $tailscale)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit { saveTailscale() }
                if let r = session.route {
                    LabeledContent("Current route", value: "\(r.kind == .lan ? "LAN" : "Internet") · \(r.address)")
                }
            }
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Frame rate")
                    Picker("Frame rate", selection: $settings.fps) {
                        Text("30").tag(30)
                        Text("60 FPS").tag(60)
                        Text("120 FPS").tag(120)
                    }
                    .pickerStyle(.segmented)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Codec")
                    Picker("Codec", selection: $settings.preferHEVC) {
                        Text("HEVC (H.265)").tag(true)
                        Text("H.264").tag(false)
                    }
                    .pickerStyle(.segmented)
                }
                Picker("Resolution", selection: $settings.resolution) { ForEach(StreamResolution.allCases) { Text($0.label).tag($0) } }
                Picker("Bitrate", selection: $settings.bitrateKbps) {
                    Text("Automatic").tag(0)
                    ForEach([10_000, 20_000, 30_000, 50_000, 80_000], id: \.self) { Text("\($0 / 1000) Mbps").tag($0) }
                }
                Toggle("Adaptive quality", isOn: $settings.adaptiveQuality)
                Toggle("Show stats overlay", isOn: $settings.showStats)
                Picker("PC encoder", selection: Binding(get: { session.sunshineEncoder }, set: { e in
                    Task { do { try await session.setEncoder(e) } catch { encoderError = error.localizedDescription } }
                })) { ForEach(HostEncoder.allCases) { Text($0.label).tag($0) } }
                .disabled(session.state != .streaming)
            } header: { Text("Stream") } footer: {
                Text("Changes apply right away (the picture pauses for about a second). HEVC gives sharper text at the same bitrate; H.264 is the fallback if HEVC ever shows artifacts. 120 FPS needs the PC to capture and encode it - the stats overlay shows the real rate. Adaptive quality lowers bitrate, then frame rate, then resolution when Wi-Fi gets busy, and goes back up once the link is clean.")
            }
            .onChange(of: settings.fps) { _, _ in Task { await session.applyStreamSettings() } }
            .onChange(of: settings.preferHEVC) { _, _ in Task { await session.applyStreamSettings() } }
            .onChange(of: settings.resolution) { _, _ in Task { await session.applyStreamSettings() } }
            .onChange(of: settings.bitrateKbps) { _, _ in Task { await session.applyStreamSettings() } }
            .onChange(of: settings.adaptiveQuality) { _, on in Task { await session.adaptiveQualityChanged(on) } }
            Section("Input") {
                VStack(alignment: .leading) {
                    Text("Pointer speed")
                    Slider(value: $settings.pointerSpeed, in: 0.4...3)
                }
                Toggle("Tap to click", isOn: $settings.tapToClick)
                Toggle("Haptics", isOn: $settings.haptics)
                NavigationLink("Gestures") { GestureHelpView() }
            }
            Section("Session") {
                Picker("Audio output", selection: Binding(get: { settings.audioOutput }, set: { o in Task { await session.applyAudioOutput(o) } })) {
                    ForEach(AudioOutput.allCases) { Text($0.label).tag($0) }
                }
                if let s = session.startup["agentTaskRegistered"] as? Bool {
                    LabeledContent("Starts with Windows", value: s ? "Yes" : "No")
                }
                if let v = session.sunshineVersion { LabeledContent("Sunshine", value: v) }
                if let v = session.agentVersion { LabeledContent("Orion Agent", value: v) }
            }
            Section("Trusted devices on this PC") {
                if devices.isEmpty { Text("Connect to see devices").foregroundStyle(Theme.muted) }
                ForEach(devices.indices, id: \.self) { i in
                    let d = devices[i]
                    HStack {
                        Image(systemName: "iphone")
                        Text(d["name"] as? String ?? "Device")
                        if d["self"] as? Bool == true { Text("This iPhone").font(.caption).foregroundStyle(Theme.muted) }
                        Spacer()
                        if d["self"] as? Bool != true, let fp = d["fingerprint"] as? String {
                            Button("Revoke", role: .destructive) { Task { await session.revokeDevice(fp); devices = await session.trustedDevices() } }
                                .font(.caption)
                        }
                    }
                }
            }
            Section {
                Button("Disconnect", role: .destructive) { Task { await session.disconnect(); dismiss() } }
                    .disabled(session.state != .streaming)
                Button("Forget \(session.hostName)", role: .destructive) { confirmForget = true }
            } footer: {
                Text("Orion \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "") · GPL-3.0 · uses Sunshine/Moonlight protocol")
            }
        }
        .navigationTitle("Settings")
        .task {
            tailscale = session.host?.tailscaleName ?? ""
            devices = await session.trustedDevices()
        }
        .onDisappear { saveTailscale() }
        .confirmationDialog("Forget this PC?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget and unpair", role: .destructive) { Task { await session.forgetHost(); dismiss() } }
        } message: { Text("You'll need to pair again with the QR code.") }
        .actionError($encoderError)

        if embedded {
            content
        } else {
            NavigationStack {
                content.toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            }
        }
    }

    private func saveTailscale() {
        guard var h = session.host else { return }
        let v = tailscale.trimmingCharacters(in: .whitespaces)
        h.tailscaleName = v.isEmpty ? nil : v
        HostStore.save(h)
        session.host = h
    }
}


/// Every finished transfer (kept across launches), with where it was saved and its SHA-256.
struct TransferHistoryView: View {
    let history: TransferHistory
    var onReveal: (String, String) -> Void

    var body: some View {
        List {
            if history.entries.isEmpty {
                Text("Nothing transferred yet.").foregroundStyle(Theme.muted)
            }
            ForEach(history.entries) { e in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Image(systemName: e.toPC ? "arrow.up.right" : "arrow.down.left").foregroundStyle(Theme.accent)
                        Text(e.savedName).lineLimit(1).foregroundStyle(Theme.text)
                        Spacer()
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.green).accessibilityLabel("Verified")
                    }
                    Text("\(ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file)) · \(e.toPC ? "PC: Downloads › " + e.folder : "iPhone: Files › Orion › Received") · \(e.date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(Theme.muted)
                    if !e.sha256.isEmpty {
                        Text("SHA-256 \(e.sha256.prefix(16))…").font(.caption2.monospaced()).foregroundStyle(Theme.muted)
                    }
                }
                .swipeActions {
                    if e.toPC { Button("Show on PC") { onReveal(e.dest, e.savedName) }.tint(Theme.accent) }
                }
                .listRowBackground(Theme.surface)
            }
        }
        .navigationTitle("Transfer history")
        .toolbar {
            if !history.entries.isEmpty {
                ToolbarItem(placement: .destructiveAction) { Button("Clear") { history.clear() } }
            }
        }
    }
}
