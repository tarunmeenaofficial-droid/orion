import AVFoundation
import SwiftUI

/// Small vector app mark (no bitmap assets).
struct OrionMark: View {
    var size: CGFloat = 56
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).fill(Theme.accent)
            Circle().stroke(Theme.text, lineWidth: size * 0.11).padding(size * 0.24)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct WelcomeView: View {
    @Environment(SessionModel.self) private var session
    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            OrionMark(size: 72)
            Text("Orion").font(.largeTitle.bold()).foregroundStyle(Theme.text)
            Text("Use your iPhone as a touchscreen, trackpad, keyboard and speaker for your PC.")
                .font(.body).foregroundStyle(Theme.muted).multilineTextAlignment(.center).padding(.horizontal, 32)
            Spacer()
            Button {
                session.screen = .pairing
            } label: {
                Text("Pair PC").font(.headline).frame(maxWidth: .infinity).frame(height: 52)
            }
            .buttonStyle(.borderedProminent)
            .padding(.horizontal, Theme.padding)
            Text("On the PC: Orion tray icon › Pair iPhone…").font(.footnote).foregroundStyle(Theme.muted)
                .padding(.bottom, 24)
        }
    }
}

struct ConnectingView: View {
    @Environment(SessionModel.self) private var session
    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "laptopcomputer").font(.system(size: 54, weight: .regular)).foregroundStyle(Theme.accent)
            Text("Orion").font(.title.bold()).foregroundStyle(Theme.text)
            HStack(spacing: 12) {
                ProgressView().tint(Theme.muted)
                Text(session.statusText.isEmpty ? "Connecting to \(session.hostName)…" : session.statusText)
                    .foregroundStyle(Theme.text).lineLimit(2)
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .padding(.horizontal, 24)
            .accessibilityElement(children: .combine)
            Spacer()
            Button("Cancel") { session.cancelStarting() }.padding(.bottom, 8)
            Button("Choose another device") {
                session.cancelConnect()
                session.screen = .pairing
            }
            .padding(.bottom, 24)
        }
    }
}

struct HomeView: View {
    @Environment(SessionModel.self) private var session
    @State private var showSettings = false
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Saved devices").font(.title3.weight(.semibold)).foregroundStyle(Theme.muted)
                    ForEach(HostStore.all()) { h in
                        DeviceCard(host: h, isCurrent: h.id == session.host?.id)
                    }
                    Button {
                        session.screen = .pairing
                    } label: {
                        HStack {
                            Image(systemName: "plus").font(.title3)
                            Text("Pair new device").font(.headline)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(Theme.muted)
                        }
                        .padding(Theme.padding)
                        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.text)
                }
                .padding(Theme.padding)
            }
            .background(Theme.background)
            .navigationTitle("Orion")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
    }
}

private struct DeviceCard: View {
    @Environment(SessionModel.self) private var session
    let host: SavedHost
    let isCurrent: Bool
    init(host: SavedHost, isCurrent: Bool) {
        self.host = host
        self.isCurrent = isCurrent
    }

    var statusText: String {
        if isCurrent, session.state == .streaming { return "Connected · \(session.route?.kind == .internet ? "Internet" : "LAN")" }
        if let d = host.lastConnected { return "Last connected \(d.formatted(.relative(presentation: .named)))" }
        return "Paired"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Image(systemName: "laptopcomputer").font(.system(size: 30)).foregroundStyle(Theme.text)
                VStack(alignment: .leading, spacing: 4) {
                    Text(host.name).font(.title3.weight(.semibold)).foregroundStyle(Theme.text)
                    HStack(spacing: 6) {
                        // Status is never shown as live unless we actually have a session.
                        Circle().fill(isCurrent && session.state == .streaming ? Theme.green : Theme.muted).frame(width: 8, height: 8)
                        Text(statusText).font(.subheadline).foregroundStyle(isCurrent && session.state == .streaming ? Theme.green : Theme.muted)
                    }
                }
                Spacer()
            }
            Button {
                if session.host?.id != host.id { session.host = host }
                session.connect(userInitiated: true)
            } label: {
                Label("Connect", systemImage: "bolt.horizontal.fill").font(.headline).frame(maxWidth: .infinity).frame(height: 50)
            }
            .buttonStyle(.borderedProminent)
            if isCurrent || session.host == nil { CableTransferButton() }
        }
        .padding(Theme.padding)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
    }
}

/// "Cable transfer" button: shown whenever the iPhone is plugged into the PC, even with no Wi-Fi.
struct CableTransferButton: View {
    @State private var show = false
    var body: some View {
        if CableStatus.shared.available {
            Button { show = true } label: {
                Label("Cable transfer", systemImage: "cable.connector").font(.headline).frame(maxWidth: .infinity).frame(height: 48)
            }
            .buttonStyle(.bordered)
            .tint(.green)
            .sheet(isPresented: $show) { NavigationStack { TransferView() } }
        }
    }
}

struct OfflineView: View {
    @Environment(SessionModel.self) private var session
    @State private var showSettings = false
    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Button { session.cancelConnect() } label: { Image(systemName: "chevron.left").font(.title3) }
                    .accessibilityLabel("Back")
                Spacer()
            }
            .padding(.horizontal, Theme.padding)
            Spacer()
            ZStack {
                Image(systemName: "laptopcomputer").font(.system(size: 80, weight: .ultraLight)).foregroundStyle(Theme.muted)
                Image(systemName: "wifi.slash").font(.system(size: 22, weight: .semibold)).foregroundStyle(Theme.muted).offset(y: -6)
            }
            Text(session.offlineReason?.title ?? "Device offline").font(.title.bold()).foregroundStyle(Theme.text)
            Text(session.hostName).font(.title3).foregroundStyle(Theme.text)
            Text(session.offlineReason?.detail ?? "").font(.subheadline).foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center).padding(.horizontal, 32)
            if let lastSeen = session.host?.lastConnected {
                Text("Last connected \(lastSeen.formatted(.relative(presentation: .named)))").font(.footnote).foregroundStyle(Theme.muted)
            }
            Text("Automatic retry every 30 seconds").font(.footnote).foregroundStyle(Theme.muted)
            Spacer()
            VStack(spacing: 12) {
                if session.offlineReason == .authFailed {
                    Button { session.screen = .pairing } label: {
                        Text("Pair again").font(.headline).frame(maxWidth: .infinity).frame(height: 52)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button { session.connect(userInitiated: true) } label: {
                        Text("Retry now").font(.headline).frame(maxWidth: .infinity).frame(height: 52)
                    }
                    .buttonStyle(.borderedProminent)
                }
                CableTransferButton()
                Button { showSettings = true } label: {
                    Label("Connection settings", systemImage: "gearshape").frame(maxWidth: .infinity).frame(height: 48)
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal, Theme.padding)
            .padding(.bottom, 20)
            .frame(maxWidth: 520)
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
    }
}

// MARK: - Pairing

struct PairingView: View {
    @Environment(SessionModel.self) private var session
    @State private var model = PairingModel()
    @State private var code = ""
    @State private var address = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                switch model.step {
                case .scan:
                    Text("Scan the QR code shown on your PC").font(.headline).foregroundStyle(Theme.text)
                    QRScannerView { model.scanned($0) }
                        .frame(height: 320)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
                        .accessibilityLabel("Camera viewfinder for the pairing QR code")
                    Text("On the PC: right-click the Orion tray icon › Pair iPhone…").font(.footnote).foregroundStyle(Theme.muted)
                    Button("Enter code manually") { model.step = .manual }
                case .manual:
                    Form {
                        Section("Pairing code") {
                            TextField("ABCD-EFGH", text: $code)
                                .textInputAutocapitalization(.characters).autocorrectionDisabled()
                                .font(.system(.title3, design: .monospaced))
                        }
                        Section {
                            TextField("192.168.1.20 or victus (Tailscale)", text: $address)
                                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        } header: { Text("PC address") } footer: { Text("Shown under the code in the PC's pairing window.") }
                        Button("Pair") { model.manual(code: code, address: address) }.disabled(code.count < 8 || address.isEmpty)
                    }
                    .scrollContentBackground(.hidden)
                case .connecting(let msg):
                    Spacer()
                    ProgressView(msg).tint(Theme.muted)
                    Spacer()
                case .confirm(let sas):
                    Spacer()
                    Text("Check the code on your PC").font(.headline).foregroundStyle(Theme.text)
                    Text(sas.map { String($0) }.joined(separator: " "))
                        .font(.system(size: 40, weight: .semibold, design: .monospaced)).foregroundStyle(Theme.text)
                        .accessibilityLabel("Security code \(sas.map { String($0) }.joined(separator: " "))")
                    Text("If it matches, click Yes on the PC to allow this iPhone.")
                        .font(.subheadline).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                    ProgressView().tint(Theme.muted)
                    Spacer()
                case .finishing:
                    Spacer()
                    ProgressView("Securing the stream…").tint(Theme.muted)
                    Spacer()
                case .failed(let msg):
                    Spacer()
                    Image(systemName: "exclamationmark.triangle").font(.system(size: 40)).foregroundStyle(Theme.red)
                    Text(msg).multilineTextAlignment(.center).foregroundStyle(Theme.text).padding(.horizontal)
                    Button("Try again") { model.cancel() }.buttonStyle(.borderedProminent)
                    Spacer()
                }
            }
            .padding(Theme.padding)
            .background(Theme.background)
            .navigationTitle("Pair new device")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: session.pendingPairURL) {
                if let link = session.pendingPairURL {
                    session.pendingPairURL = nil
                    model.scanned(link)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        model.cancel()
                        session.screen = session.host == nil ? .welcome : .home
                    }
                }
            }
        }
    }
}

/// Camera QR scanner (AVFoundation metadata output). Asks for camera permission in context.
struct QRScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let c = ScannerController()
        c.onCode = onCode
        return c
    }
    func updateUIViewController(_ vc: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?
        private var delivered = false
        private let label = UILabel()

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            label.textColor = .secondaryLabel
            label.numberOfLines = 0
            label.textAlignment = .center
            label.frame = view.bounds.insetBy(dx: 20, dy: 20)
            label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(label)
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { ok ? self.setup() : self.denied() }
            }
        }

        private func denied() {
            label.text = "Camera access is off. Allow it in Settings, or enter the code manually."
        }

        private func setup() {
            guard let dev = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: dev),
                  session.canAddInput(input) else { return denied() }
            session.addInput(input)
            let out = AVCaptureMetadataOutput()
            guard session.canAddOutput(out) else { return }
            session.addOutput(out)
            out.setMetadataObjectsDelegate(self, queue: .main)
            out.metadataObjectTypes = [.qr]
            let p = AVCaptureVideoPreviewLayer(session: session)
            p.videoGravity = .resizeAspectFill
            p.frame = view.bounds
            view.layer.addSublayer(p)
            preview = p
            DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let s = session
            DispatchQueue.global().async { s.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !delivered, let o = objects.first as? AVMetadataMachineReadableCodeObject, let s = o.stringValue else { return }
            delivered = true
            onCode?(s)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.delivered = false }
        }
    }
}
