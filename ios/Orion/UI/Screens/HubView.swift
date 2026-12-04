import SwiftUI

/// The first screen after connecting. Nothing streams here: each tile starts only what its mode
/// needs (see AppMode). A running batch shows as a download-style pill at the bottom.
struct HubView: View {
    @Environment(SessionModel.self) private var session
    @State private var pendingMode: AppMode?

    private static let blue = Color(red: 0.30, green: 0.55, blue: 1.0)
    private static let purple = Color(red: 0.55, green: 0.42, blue: 0.96)
    private static let orange = Color(red: 0.98, green: 0.45, blue: 0.09)

    var body: some View {
        @Bindable var s = session
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                status
                if let msg = session.hubMessage {
                    Label(msg, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                Text("CHOOSE A MODE")
                    .font(.caption.weight(.semibold)).tracking(1.6)
                    .foregroundStyle(Theme.muted)
                    .padding(.top, 4)
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    ModeTile(title: "Desktop", subtitle: "Watch and control", icon: "display", tint: Self.blue,
                             uses: (true, true, true)) { open(.desktop) }
                    ModeTile(title: "Transfer", subtitle: "Originals, full speed", icon: "arrow.up.arrow.down", tint: Self.blue,
                             uses: nil, badge: "FULL FOCUS", highlighted: true) { session.openTransfer() }
                    ModeTile(title: "Keyboard & Trackpad", subtitle: "Sound stays on the PC", icon: "keyboard", tint: Self.purple,
                             uses: (true, false, true)) { open(.trackpad) }
                    ModeTile(title: "Audio", subtitle: "PC sound, no video", icon: "speaker.wave.2.fill", tint: Self.orange,
                             uses: (false, true, false)) { open(.audio) }
                    SmallTile(title: "Clipboard", subtitle: "Copy both ways", icon: "doc.on.clipboard") { s.sheet = .clipboard }
                    Menu {
                        Button { s.sheet = .display } label: { Label("Display & projector", systemImage: "display.2") }
                        Button { s.sheet = .power } label: { Label("Power", systemImage: "power") }
                        Button { s.sheet = .privacy } label: { Label("Privacy mode", systemImage: "eye.slash") }
                    } label: {
                        SmallTileLabel(title: "PC controls", subtitle: "Display · power", icon: "bolt.fill")
                    }
                    .accessibilityLabel("PC controls")
                }
                Spacer(minLength: 100)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
        }
        .scrollIndicators(.hidden)
        .safeAreaInset(edge: .bottom) {
            if session.transfers.batchSummary != nil {
                TransferPill().padding(.horizontal, 16).padding(.bottom, 6)
            }
        }
        .background(
            RadialGradient(colors: [Color(red: 0.07, green: 0.13, blue: 0.23), Color(red: 0.03, green: 0.035, blue: 0.05)],
                           center: .top, startRadius: 0, endRadius: 520)
                .ignoresSafeArea()
        )
        .sheet(item: $s.sheet) { kind in
            SheetRouter(kind: kind).presentationDetents(kind == .settings || kind == .transfer ? [.large] : [.medium, .large])
        }
        .confirmationDialog("A transfer is running", isPresented: Binding(get: { pendingMode != nil }, set: { if !$0 { pendingMode = nil } }),
                            titleVisibility: .visible, presenting: pendingMode) { m in
            Button("Pause transfer") {
                session.transfers.pauseForStream()
                session.openMode(m)
            }
            Button("Share speed") {
                session.shareSpeedWithStream()
                session.openMode(m)
            }
            Button("Not now", role: .cancel) {}
        } message: { _ in
            Text(pillText + "\n\nPause: the desktop gets the whole connection; the transfer continues when you come back here. " +
                 "Share: both run; files over the cable keep their speed.")
        }
        .onAppear { Orientation.request(.portrait) }
    }

    private var header: some View {
        HStack {
            Text("ORION").font(.system(size: 15, weight: .bold, design: .rounded)).tracking(4.5)
                .foregroundStyle(Color(red: 0.62, green: 0.71, blue: 0.84))
            Spacer()
            Menu {
                Button { session.sheet = .settings } label: { Label("Settings", systemImage: "gearshape") }
                Button(role: .destructive) { Task { await session.disconnect() } } label: {
                    Label("Disconnect", systemImage: "xmark.circle")
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background(Color.white.opacity(0.05), in: Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.08)))
            }
            .accessibilityLabel("More")
        }
        .foregroundStyle(Theme.text)
    }

    private var status: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(connected ? Theme.green : Color.orange).frame(width: 8, height: 8)
                    .shadow(color: connected ? Theme.green : .clear, radius: 5)
                Text(connected ? "Connected" : "Reconnecting…").font(.subheadline.weight(.medium))
                    .foregroundStyle(connected ? Theme.green : .orange)
            }
            Text(session.hostName).font(.system(size: 34, weight: .semibold, design: .rounded)).foregroundStyle(Theme.text)
                .lineLimit(1).minimumScaleFactor(0.6)
            HStack(spacing: 8) {
                if CableStatus.shared.available { chip("Cable", "cable.connector") }
                if let r = session.route { chip(r.kind == .internet ? "Internet" : "Wi-Fi", r.kind == .internet ? "globe" : "wifi") }
                Text("Paired · encrypted").font(.caption).foregroundStyle(Theme.muted)
                    .padding(.horizontal, 10).frame(height: 28)
                    .background(Color.white.opacity(0.05), in: Capsule())
            }
        }
    }

    private var connected: Bool { session.state == .authenticated || session.state == .streaming }

    private func chip(_ text: String, _ icon: String) -> some View {
        Label(text, systemImage: icon).font(.caption.weight(.medium))
            .foregroundStyle(Color(red: 0.73, green: 0.82, blue: 1.0))
            .padding(.horizontal, 10).frame(height: 28)
            .background(Self.blue.opacity(0.14), in: Capsule())
            .overlay(Capsule().stroke(Self.blue.opacity(0.35)))
    }

    private var pillText: String {
        guard let b = session.transfers.batchSummary else { return "" }
        let f = ByteCountFormatter()
        var t = "\(b.finished) of \(b.files) files · \(f.string(fromByteCount: b.done)) of \(f.string(fromByteCount: b.total))"
        if let left = b.secondsLeft { t += " · \(TransferRow.duration(TimeInterval(left))) left" }
        return t
    }

    /// Desktop and Keyboard & Trackpad share the connection with a running batch: ask first.
    private func open(_ m: AppMode) {
        let t = session.transfers
        if (m == .desktop || m == .trackpad), t.isRunning, t.batchSummary?.active == true {
            pendingMode = m
        } else {
            session.openMode(m)
        }
    }
}

/// A big mode tile; `uses` lights up screen / sound / input.
private struct ModeTile: View {
    let title: String, subtitle: String, icon: String, tint: Color
    let uses: (Bool, Bool, Bool)?
    var badge: String?
    var highlighted = false
    let action: () -> Void

    init(title: String, subtitle: String, icon: String, tint: Color, uses: (Bool, Bool, Bool)?, badge: String? = nil,
         highlighted: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.tint = tint
        self.uses = uses
        self.badge = badge
        self.highlighted = highlighted
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading) {
                HStack(alignment: .top) {
                    Image(systemName: icon).font(.system(size: 19, weight: .semibold))
                        .foregroundStyle(highlighted ? .white : tint)
                        .frame(width: 40, height: 40)
                        .background(highlighted ? tint : tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Spacer()
                    if let badge {
                        Text(badge).font(.system(size: 10, weight: .bold)).foregroundStyle(Color(red: 0.73, green: 0.82, blue: 1.0))
                    } else if let u = uses {
                        HStack(spacing: 5) {
                            Image(systemName: "display").opacity(u.0 ? 1 : 0.25)
                            Image(systemName: "speaker.wave.2").opacity(u.1 ? 1 : 0.25)
                            Image(systemName: "keyboard").opacity(u.2 ? 1 : 0.25)
                        }
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color(red: 0.62, green: 0.71, blue: 0.84))
                        .accessibilityHidden(true)
                    }
                }
                Spacer(minLength: 8)
                Text(title).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text)
                    .multilineTextAlignment(.leading).lineLimit(2).minimumScaleFactor(0.85)
                Text(subtitle).font(.system(size: 12.5)).foregroundStyle(highlighted ? Color(red: 0.79, green: 0.85, blue: 0.96) : Theme.muted)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 132, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(highlighted ? AnyShapeStyle(LinearGradient(colors: [tint.opacity(0.24), tint.opacity(0.06)],
                                                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                                      : AnyShapeStyle(Color.white.opacity(0.045)))
            )
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(highlighted ? tint.opacity(0.6) : Color.white.opacity(0.08)))
            .shadow(color: highlighted ? tint.opacity(0.2) : .clear, radius: 14, y: 8)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title). \(subtitle)")
    }
}

private struct SmallTileLabel: View {
    let title: String, subtitle: String, icon: String
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 16, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 14, weight: .semibold))
                Text(subtitle).font(.system(size: 11.5)).foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(Theme.text)
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 76)
        .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color.white.opacity(0.07)))
    }
}

private struct SmallTile: View {
    let title: String, subtitle: String, icon: String
    let action: () -> Void
    var body: some View {
        Button(action: action) { SmallTileLabel(title: title, subtitle: subtitle, icon: icon) }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title). \(subtitle)")
    }
}

/// The running (or just finished) batch as a download bar; tap opens Transfer.
struct TransferPill: View {
    @Environment(SessionModel.self) private var session

    var body: some View {
        let t = session.transfers
        if let b = t.batchSummary {
            let f = ByteCountFormatter()
            Button { session.openTransfer() } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(title(b, t), systemImage: b.active ? "arrow.up.arrow.down" : "checkmark.seal.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(b.active || t.verifying != nil ? Theme.text : (b.failed > 0 ? .orange : Theme.green))
                        Spacer()
                        Text("\(b.finished)/\(b.files)").font(.caption.monospacedDigit()).foregroundStyle(Theme.muted)
                    }
                    ProgressView(value: t.verifying.map { Double($0.done) / Double(max($0.total, 1)) } ?? b.fraction)
                        .tint(b.active ? Color(red: 0.30, green: 0.55, blue: 1.0) : Theme.green)
                    Text(detail(b, f)).font(.caption.monospacedDigit()).foregroundStyle(Theme.muted).lineLimit(1)
                }
                .padding(14)
                .background(Color(red: 0.05, green: 0.08, blue: 0.13).opacity(0.96), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(Color(red: 0.49, green: 0.65, blue: 1.0).opacity(0.28)))
                .shadow(color: .black.opacity(0.5), radius: 16, y: 8)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens Transfer")
        }
    }

    private func title(_ b: TransferManager.BatchSummary, _ t: TransferManager) -> String {
        if t.spaceProblem != nil { return "Not enough space on the PC" }
        if t.verifying != nil { return "Checking originals…" }
        if b.active { return b.paused > 0 && b.paused + b.finished + b.failed == b.files ? "Transfer paused" : "Sending \(b.files) files" }
        if b.failed > 0 { return "\(b.failed) failed" }
        return "All \(b.files) originals on the PC"
    }

    private func detail(_ b: TransferManager.BatchSummary, _ f: ByteCountFormatter) -> String {
        var s = "\(f.string(fromByteCount: b.done)) of \(f.string(fromByteCount: b.total))"
        if b.active, b.bytesPerSecond > 0 { s += String(format: " · %.0f MB/s", b.bytesPerSecond / 1_000_000) }
        if b.active, let left = b.secondsLeft { s += " · \(TransferRow.duration(TimeInterval(left))) left" }
        return s
    }
}

/// Clipboard both ways, without opening a stream.
struct ClipboardView: View {
    @Environment(SessionModel.self) private var session
    @State private var status: String?
    @State private var busy = false

    var body: some View {
        List {
            Section {
                row("Copy iPhone clipboard to PC", "arrow.up.doc.on.clipboard") {
                    let n = try await session.sendClipboardToPC(paste: false)
                    return "\(n) characters copied to the PC"
                }
                row("Copy PC clipboard to iPhone", "arrow.down.doc.on.clipboard") {
                    let n = try await session.copyClipboardFromPC()
                    return "\(n) characters copied to the iPhone"
                }
            } footer: {
                Text(status ?? "Text only, up to 1 MB. To paste straight at the PC's cursor, use Shortcuts inside Desktop.")
            }
        }
        .navigationTitle("Clipboard")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ title: String, _ icon: String, _ action: @escaping () async throws -> String) -> some View {
        Button {
            guard !busy else { return }
            busy = true
            Task {
                do { status = try await action() } catch { status = error.localizedDescription }
                busy = false
            }
        } label: {
            Label(title, systemImage: icon)
        }
        .disabled(busy)
    }
}
