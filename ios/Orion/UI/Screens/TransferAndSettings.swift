import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - File transfer

struct TransferView: View {
    @Environment(SessionModel.self) private var session
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFiles = false
    @State private var showBrowser = false

    private var transfers: TransferManager { session.transfers }

    var body: some View {
        List {
            Section {
                PhotosPicker(selection: $photoItems, matching: .any(of: [.images, .videos, .livePhotos]),
                             preferredItemEncoding: .current, photoLibrary: .shared()) {
                    Label("Send photos & videos to PC", systemImage: "photo.on.rectangle")
                }
                Button { showFiles = true } label: { Label("Send files to PC", systemImage: "square.and.arrow.up") }
                Button { showBrowser = true } label: { Label("Receive from PC", systemImage: "square.and.arrow.down") }
                Picker("Save on PC to", selection: Binding(get: { transfers.destination }, set: { transfers.destination = $0 })) {
                    Text("Downloads").tag("downloads")
                    Text("Documents").tag("documents")
                    Text("Pictures").tag("pictures")
                    Text("Videos").tag("videos")
                    Text("Desktop").tag("desktop")
                }
            } footer: {
                Text("Originals are sent byte for byte (HEIC, ProRAW, ProRes, Live Photo video) and verified with SHA-256. Keep Orion open for large files.")
            }
            if !transfers.items.isEmpty {
                Section {
                    ForEach(transfers.items) { TransferRow(item: $0, manager: transfers) }
                } header: {
                    HStack {
                        Text("Transfers")
                        Spacer()
                        Button("Clear finished") { transfers.clearFinished() }.font(.caption)
                    }
                }
            }
        }
        .navigationTitle("File transfer")
        .onChange(of: photoItems) { _, items in
            let ids = items.compactMap(\.itemIdentifier)
            photoItems = []
            guard !ids.isEmpty else { return }
            Task {
                // Original-resource export needs library read access (asked only when used).
                let st = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                if st == .authorized || st == .limited { transfers.enqueueAssets(ids) }
            }
        }
        .sheet(isPresented: $showFiles) {
            DocumentPicker { urls in transfers.enqueueFiles(urls, scoped: true) }
        }
        .sheet(isPresented: $showBrowser) { RemoteBrowser(dir: "downloads", path: "") }
    }
}

struct TransferRow: View {
    @Bindable var item: TransferManager.Item
    let manager: TransferManager
    @State private var saved = false
    init(item: TransferManager.Item, manager: TransferManager) {
        self.item = item
        self.manager = manager
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.title2).frame(width: 34).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).lineLimit(1).foregroundStyle(Theme.text)
                Text(subtitle).font(.caption).foregroundStyle(Theme.muted).monospacedDigit()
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
        case .queued: return "\(dir) · \(size) · queued"
        case .hashing: return "\(dir) · preparing original…"
        case .sending, .receiving:
            let speed = f.string(fromByteCount: Int64(item.bytesPerSecond)) + "/s"
            let eta = item.eta.map { " · \(Int($0))s left" } ?? ""
            return "\(f.string(fromByteCount: item.transferred)) of \(size) · \(speed)\(eta)"
        case .paused: return "Paused · \(f.string(fromByteCount: item.transferred)) of \(size)"
        case .verifying: return "Verifying SHA-256…"
        case .done: return "\(size) · checksum verified"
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
            if item.direction == .toPC, item.localURL != nil {
                Button { manager.resume(item) } label: { Image(systemName: "arrow.clockwise.circle") }.buttonStyle(.borderless)
                    .accessibilityLabel("Resume")
            }
        case .done:
            if item.direction == .toPhone, ["mov", "mp4", "heic", "jpg", "jpeg", "png", "dng"].contains((item.name as NSString).pathExtension.lowercased()) {
                Button(saved ? "Saved" : "Save to Photos") { Task { saved = await manager.saveToPhotos(item) } }
                    .font(.caption).buttonStyle(.bordered).disabled(saved)
            } else {
                Image(systemName: "checkmark.circle").foregroundStyle(Theme.green).accessibilityLabel("Verified")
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
        guard let host = session.host, let route = session.route else {
            error = "Not connected."
            return
        }
        do {
            let c = try await AgentClient.connect(host: route.ip, port: host.agentPort, fingerprint: host.agentFingerprint, role: .files)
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
