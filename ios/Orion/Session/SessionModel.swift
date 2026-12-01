import Network
import Observation
import Security
import SwiftUI

enum Screen: Equatable { case welcome, pairing, connecting, home, offline, viewer }
enum ControlMode: String, CaseIterable { case touch, mousepad, keyboard }

enum OfflineReason: Equatable {
    case hostUnreachable, localNetworkDenied, authFailed, networkUnavailable, sunshineNotRunning, pairingRequired
    case other(String)

    var title: String {
        switch self {
        case .hostUnreachable: return "Device offline"
        case .localNetworkDenied: return "Local Network access is off"
        case .authFailed: return "Not authorized"
        case .networkUnavailable: return "No network"
        case .sunshineNotRunning: return "Streaming service stopped"
        case .pairingRequired: return "Pairing needed"
        case .other: return "Couldn't connect"
        }
    }
    var detail: String {
        switch self {
        case .hostUnreachable: return "The PC didn't answer on your Wi-Fi or over Tailscale. Make sure it's on, awake and online."
        case .localNetworkDenied: return "Allow Orion in Settings › Privacy & Security › Local Network, then retry."
        case .authFailed: return "This PC no longer trusts this iPhone, or its identity changed. Pair again."
        case .networkUnavailable: return "Your iPhone isn't connected to Wi-Fi or mobile data."
        case .sunshineNotRunning: return "Orion Agent is running, but the Sunshine streaming service on the PC isn't. Restart the PC or reinstall Orion."
        case .pairingRequired: return "The PC's streaming service forgot this iPhone. Tap Retry to re-pair automatically."
        case .other(let m): return m
        }
    }
}

enum ConnState: Equatable {
    case unpaired, pairing, saved, connecting, authenticated, negotiating, streaming, reconnecting(Int), offline, disconnected
}

/// The connection state machine (docs/ARCHITECTURE.md §5). "Streaming" is only entered on the
/// first decoded frame. Every wait has a timeout and a cancel path.
@Observable
@MainActor
final class SessionModel {
    static let shared = SessionModel()

    var screen: Screen = .welcome
    var state: ConnState = .unpaired
    var host: SavedHost?
    var statusText = ""
    var offlineReason: OfflineReason?
    var route: Route?
    var poorConnection = false
    /// Live numbers for the stats overlay (updated once a second while streaming).
    var linkStats = LinkStats()
    /// A quality/setting change is relaunching the stream (about a second).
    var adjustingQuality = false
    var controlMode: ControlMode = .touch
    var drawerOpen = false
    var sheet: SheetKind?
    var lastError: String?
    /// Pairing link opened from the Camera app; consumed by PairingView.
    var pendingPairURL: String?

    // Host state mirrored from agent events (real values only).
    var hostName: String { host?.name ?? "PC" }
    var privacy = PrivacyState()
    var display = DisplayState()
    var audio = AudioState()
    var sunshineVersion: String?
    var sunshineEncoder: HostEncoder = .auto
    var agentVersion: String?
    var startup: [String: Any] = [:]

    let transfers = TransferManager()
    private(set) var agent: AgentClient?
    private var sunshine: SunshineHTTP?
    private var manualDisconnect = false
    private var connectTask: Task<Void, Never>?
    private var retryTimer: Task<Void, Never>?
    private var attempt = 0
    private let pathMonitor = NWPathMonitor()
    private var networkAvailable = true
    private var streamConfig: StreamConfig?
    private var adaptive: AdaptiveQuality?
    private var qualityOverride: QualityStep?
    private var statsWatch: Task<Void, Never>?
    private var netInfo: [String: Any] = [:]
    private var firstFrameWatch: Task<Void, Never>?
    private var logFlush: Task<Void, Never>?
    private var healthWatch: Task<Void, Never>?

    private init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let was = self.networkAvailable
                self.networkAvailable = path.status == .satisfied
                if !was && self.networkAvailable && self.screen == .offline && !self.manualDisconnect { self.connect() }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "orion.path"))
        StreamEngine.shared.onEvent = { [weak self] e in Task { @MainActor in self?.handleStream(e) } }
    }

    // MARK: Lifecycle

    func launch() async {
        guard state == .unpaired || state == .saved else { return }
        if let h = HostStore.primary {
            host = h
            state = .saved
            if AppSettings.shared.autoConnect {
                connect()
            } else {
                screen = .home
            }
        } else {
            screen = .welcome
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        Log.info("app phase: \(phase), state \(state)")
        switch phase {
        case .background:
            InputSender.shared.releaseAll()  // never leave keys/buttons held on the PC
            if !(AppSettings.shared.audioOutput != .laptop && state == .streaming) {
                // Without active audio, iOS suspends us; end cleanly so the PC is not left mid-session.
                Task { await suspendStream() }
            }
        case .active:
            if host != nil, !manualDisconnect, agent == nil || !(agent?.isOpen ?? false), screen != .pairing {
                if screen == .viewer || screen == .offline || screen == .connecting { connect() }
            }
        default: break
        }
    }

    // MARK: Connect

    func connect(userInitiated: Bool = false) {
        guard let host else {
            screen = .welcome
            return
        }
        if userInitiated { manualDisconnect = false; attempt = 0 }
        connectTask?.cancel()
        retryTimer?.cancel()
        connectTask = Task { await runConnect(host) }
    }

    func cancelConnect() {
        connectTask?.cancel()
        retryTimer?.cancel()
        manualDisconnect = true
        agent?.close()
        agent = nil
        state = .disconnected
        screen = .home
    }

    private func runConnect(_ h: SavedHost) async {
        Log.info("connect: attempt \(attempt), screen \(screen), state \(state)")
        let reconnecting = screen == .viewer
        state = reconnecting ? .reconnecting(attempt) : .connecting
        if !reconnecting { screen = .connecting }
        statusText = "Connecting to \(h.name)…"
        guard networkAvailable else { return fail(.networkUnavailable) }

        do {
            // 1. Find and authenticate the agent (pinned TLS + client certificate).
            let prefs = AppSettings.shared
            let (client, r) = try await RouteSelector.connect(host: h, preference: prefs.routePreference,
                                                              allowInternet: true, allowLan: true)
            if Task.isCancelled { client.close(); return }
            attachAgent(client)
            route = r
            state = .authenticated
            agentVersion = client.hello["agentVersion"] as? String
            if let p = client.hello["privacy"] as? [String: Any] { privacy.update(p) }
            var updated = h
            updated.lastConnected = Date()
            updated.lastRoute = r.kind.rawValue
            if let info = try? await client.call("host.info"), let addrs = info["addresses"] as? [String], !addrs.isEmpty {
                updated.addresses = addrs
                startup = info["startup"] as? [String: Any] ?? [:]
            }
            if let name = client.hello["hostName"] as? String { updated.name = name }
            HostStore.save(updated)
            host = updated

            let sun = client.hello["sunshine"] as? [String: Any] ?? [:]
            sunshineVersion = sun["version"] as? String
            sunshineEncoder = HostEncoder(rawValue: (sun["encoder"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "auto") ?? .auto
            if let running = sun["running"] as? Bool, !running { return fail(.sunshineNotRunning) }

            // 2. Negotiate the stream with Sunshine on the same proven address.
            state = .negotiating
            statusText = "Starting desktop stream…"
            try await startStream(host: updated, ip: r.ip, remote: r.kind == .internet)
        } catch is CancellationError {
            return
        } catch let e as AgentError {
            switch e.code {
            case "pin", "auth": fail(.authFailed)
            case "localNetworkDenied": fail(.localNetworkDenied)
            case "pairing": fail(.pairingRequired)
            default: scheduleRetry(.hostUnreachable)
            }
        } catch let e as SunshineError {
            lastError = e.message
            scheduleRetry(.other(e.message))
        } catch {
            scheduleRetry(.other(error.localizedDescription))
        }
    }

    private func attachAgent(_ client: AgentClient) {
        agent?.close()
        agent = client
        startLogFlush(client)
        client.onEvent = { [weak self] h, _ in Task { @MainActor in self?.handleAgentEvent(h) } }
        client.onClose = { [weak self, weak client] err in
            Task { @MainActor in
                guard let self, let client, self.agent === client else { return }
                self.agent = nil
                if !self.manualDisconnect && self.screen != .pairing {
                    Log.warn("agent connection lost: \(err?.localizedDescription ?? "closed")")
                    if self.state == .streaming {
                        // Video/input run through Sunshine; keep a healthy stream and only
                        // re-establish the control channel in the background.
                        self.reconnectAgentOnly()
                    } else {
                        InputSender.shared.releaseAll()
                        self.connect()
                    }
                }
            }
        }
    }

    /// Ships the iPhone's recent log lines to the PC (they land in agent.log) every few seconds.
    private func startLogFlush(_ client: AgentClient) {
        logFlush?.cancel()
        logFlush = Task { [weak self, weak client] in
            while !Task.isCancelled {
                guard let client, self?.agent === client, client.isOpen else { return }
                let lines = Log.drain()
                if !lines.isEmpty {
                    do { try await client.send("client.log", ["lines": lines]) } catch { Log.requeue(lines); return }
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    /// While streaming, records memory use so an unexpected exit (iOS kills apps that use too much
    /// memory, without a crash report) can be recognised and explained on the next launch.
    private func startHealthWatch() {
        healthWatch?.cancel()
        healthWatch = Task { [weak self] in
            var lastLogged = 0
            while !Task.isCancelled {
                guard let self, self.state == .streaming else { RunHealth.mark(streaming: false); return }
                let mb = RunHealth.footprintMB()
                RunHealth.mark(streaming: true, memoryMB: mb)
                if abs(mb - lastLogged) >= 40 {
                    Log.info("health: memory \(mb) MB, video \(Int(StreamEngine.shared.video.measuredFps)) fps, dropped \(StreamEngine.shared.video.droppedFrames), audio underruns \(StreamEngine.shared.audio.underruns), lost packets \(StreamEngine.shared.audio.lostPackets)")
                    lastLogged = mb
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func reconnectAgentOnly() {
        guard let h = host else { return }
        Task {
            for delay in [0.5, 2.0, 5.0, 10.0] {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1e9))
                guard state == .streaming, agent == nil, !manualDisconnect else { return }
                if let res = try? await RouteSelector.connect(host: h, preference: AppSettings.shared.routePreference) {
                    attachAgent(res.0)
                    if route?.ip != res.1.ip { Log.info("control channel moved to \(res.1.address)") }
                    return
                }
            }
            Log.warn("control channel unavailable; stream continues, PC controls disabled until reconnect")
        }
    }

    private func startStream(host h: SavedHost, ip: String, remote: Bool) async throws {
        let identity = try ClientIdentity.shared()
        sunshine?.invalidate()
        let http = SunshineHTTP(host: ip, httpPort: h.sunshineHttpPort, httpsPort: h.sunshineHttpsPort, pinnedCert: h.sunshineCertDER,
                                identity: identity)
        sunshine = http
        var info: NvResponse
        do {
            info = try await http.request("/serverinfo", https: true, timeout: 6)
        } catch {
            info = NvResponse()
        }
        if h.sunshineCertDER == nil || info["PairStatus"] != "1" {
            // Self-heal: re-pair the stream through the trusted agent channel (no user action needed).
            statusText = "Re-pairing streaming service…"
            try await repairSunshine(host: h, ip: ip)
            info = try await sunshine!.request("/serverinfo", https: true, timeout: 6)
        }
        let appVersion = info["appversion"] ?? "7.1.431.-1"
        let gfe = info["GfeVersion"]
        let codecs = Int32(info["ServerCodecModeSupport"] ?? "") ?? Int32(SCM_H264)
        let current = Int(info["currentgame"] ?? "0") ?? 0

        let apps = try await sunshine!.request("/applist", https: true)
        var appId = "0"
        var lastName = ""
        for (tag, value) in apps.fields {
            if tag == "AppTitle" { lastName = value }
            if tag == "ID" {
                if appId == "0" || lastName.lowercased() == "desktop" { appId = value }
                if lastName.lowercased() == "desktop" { break }
            }
        }

        let prefs = AppSettings.shared
        let (baseW, baseH) = prefs.resolution.size
        let base = QualityStep(width: baseW, height: baseH, fps: prefs.fps, bitrateKbps: prefs.effectiveBitrate(remote: remote))
        if adaptive?.ladder.first != base {  // settings or route changed: new ladder, full quality
            adaptive = AdaptiveQuality(base: base)
            qualityOverride = nil
        }
        let step = prefs.adaptiveQuality ? (qualityOverride ?? base) : base
        let (w, hgt, fps) = (step.width, step.height, step.fps)
        let riKey = Data.random(16)
        var riKeyId: UInt32 = 0
        withUnsafeMutableBytes(of: &riKeyId) { _ = SecRandomCopyBytes(kSecRandomDefault, 4, $0.baseAddress!) }
        let bitrate = step.bitrateKbps
        let playOnPC = prefs.audioOutput != .iphone
        let verb = current != 0 ? "/resume" : "/launch"
        let suffix = String(cString: LiGetLaunchUrlQueryParameters())
        let launch = try await sunshine!.request(verb, [("appid", appId), ("mode", "\(w)x\(hgt)x\(fps)"), ("additionalStates", "1"),
                                                        ("sops", "0"), ("rikey", riKey.hex), ("rikeyid", "\(Int32(bitPattern: riKeyId))"),
                                                        ("localAudioPlayMode", playOnPC ? "1" : "0"),
                                                        ("surroundAudioInfo", "\((0x3 << 16) | 2)"), ("remoteControllersBitmap", "0"),
                                                        ("gcmap", "0"), ("gcpersist", "0")],
                                                 https: true, timeout: 20, rawQuerySuffix: suffix)
        let cfg = StreamConfig(address: ip, appVersion: appVersion, gfeVersion: gfe, rtspSessionUrl: launch["sessionUrl0"],
                               codecSupport: codecs, width: w, height: hgt, fps: fps, bitrateKbps: bitrate, remote: remote,
                               hevc: prefs.preferHEVC, riKey: riKey, riKeyId: riKeyId)
        streamConfig = cfg
        StreamEngine.shared.audio.playLocally = prefs.audioOutput != .laptop
        Log.info("stream: \(verb) app \(appId) \(w)x\(hgt)@\(fps) \(bitrate) kbps hevc=\(prefs.preferHEVC) codecs=\(codecs) via \(ip)")
        try await StreamEngine.shared.start(cfg)
        Log.info("stream: connected, waiting for first frame")
        statusText = "Waiting for the PC's screen…"
        // Streaming state is entered on the first decoded frame (handleStream .firstFrame).
        watchFirstFrame()
    }

    /// Windows only hands Sunshine a new picture when something on screen changes, so an idle
    /// desktop can leave a fresh stream without its first frame. Instead of giving up (which made the
    /// app reconnect in a loop), nudge the PC: an invisible 1-pixel mouse wiggle plus a keyframe
    /// request every 1.5 s, and only fail after ~30 s with a clear reason.
    private func watchFirstFrame() {
        firstFrameWatch?.cancel()
        firstFrameWatch = Task { [weak self] in
            for i in 0..<20 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, !Task.isCancelled, self.state == .negotiating else { return }
                if i == 0 { _ = try? await self.agent?.call("display.wake", timeout: 3) }
                if i == 2 { self.statusText = "Waking up the PC's screen…" }
                let dx: Int16 = i % 2 == 0 ? 1 : -1
                LiSendMouseMoveEvent(dx, 0)
                LiRequestIdrFrame()
            }
            guard let self, !Task.isCancelled, self.state == .negotiating else { return }
            self.scheduleRetry(.other("Connected, but the PC sent no picture. Make sure the laptop screen is on (lid open or an external display connected) and Sunshine is allowed through the firewall."))
        }
    }

    private func repairSunshine(host h: SavedHost, ip: String) async throws {
        guard let agent else { throw AgentError.closed }
        let identity = try ClientIdentity.shared()
        let pin = String(format: "%04d", Int.random(in: 0...9999))
        _ = try await agent.call("sunshine.pair", ["pin": pin])
        let http = SunshineHTTP(host: ip, httpPort: h.sunshineHttpPort, httpsPort: h.sunshineHttpsPort, pinnedCert: nil, identity: identity)
        defer { http.invalidate() }
        let result = try await MoonlightPairing.pair(http: http, pin: pin, deviceName: SessionModel.deviceName, identity: identity)
        var updated = h
        updated.sunshineCertDER = result.serverCertDER
        HostStore.save(updated)
        host = updated
        sunshine?.invalidate()
        sunshine = SunshineHTTP(host: ip, httpPort: h.sunshineHttpPort, httpsPort: h.sunshineHttpsPort,
                                pinnedCert: result.serverCertDER, identity: identity)
    }

    private func handleStream(_ e: StreamEvent) {
        switch e {
        case .started:
            break
        case .firstFrame:
            Log.info("stream: first frame decoded")
            startHealthWatch()
            startStatsWatch()
            adjustingQuality = false
            adaptive?.resetStreaks()
            firstFrameWatch?.cancel()
            state = .streaming
            attempt = 0
            offlineReason = nil
            if screen != .viewer {
                screen = .viewer
                controlMode = .touch
                Orientation.request(.landscape)
            }
            UIApplication.shared.isIdleTimerDisabled = true
        case .poorConnection(let poor):
            poorConnection = poor
        case .terminated(let code, let graceful):
            UIApplication.shared.isIdleTimerDisabled = false
            InputSender.shared.releaseAll()
            Task { await StreamEngine.shared.stop() }
            if manualDisconnect { return }
            Log.warn("stream terminated (\(code), graceful: \(graceful))")
            if graceful {
                lastError = "The PC ended the stream."
                connect()
                return
            }
            // Back off instead of reconnecting in a tight loop; after a few tries the offline screen
            // explains what is wrong.
            let reason: String
            switch code {
            case ML_ERROR_NO_VIDEO_TRAFFIC: reason = "No video reached the iPhone. The PC's firewall may be blocking Sunshine (UDP 47998-48000)."
            case ML_ERROR_NO_VIDEO_FRAME: reason = "Video arrived but couldn't be shown. Try H.264 in Settings › Stream."
            case ML_ERROR_UNEXPECTED_EARLY_TERMINATION: reason = "The PC stopped the stream right after it started. Restart Sunshine on the PC and try again."
            default: reason = "The stream stopped (code \(code)). Reconnecting…"
            }
            lastError = reason
            scheduleRetry(.other(reason))
        }
    }

    private func suspendStream() async {
        await StreamEngine.shared.stop()
        _ = try? await sunshine?.request("/cancel", https: true, timeout: 3)
    }

    // MARK: Failure / retry

    private func fail(_ reason: OfflineReason) {
        Task { await StreamEngine.shared.stop() }
        offlineReason = reason
        state = .offline
        screen = .offline
        UIApplication.shared.isIdleTimerDisabled = false
        Orientation.request(.portrait)
    }

    /// Bounded exponential backoff (0.5 → 15 s, 6 attempts), then the offline screen with
    /// Retry Now and a slow (30 s) automatic retry. Never spins forever.
    private func scheduleRetry(_ reason: OfflineReason) {
        Log.warn("retry \(attempt + 1): \(reason.detail)")
        offlineReason = reason
        let delays: [Double] = [0.5, 1, 2, 4, 8, 15]
        if attempt < delays.count && !manualDisconnect {
            let d = delays[attempt]
            attempt += 1
            state = .reconnecting(attempt)
            statusText = "Reconnecting… (attempt \(attempt))"
            retryTimer = Task {
                try? await Task.sleep(nanoseconds: UInt64(d * 1e9))
                if !Task.isCancelled { self.connect() }
            }
        } else {
            fail(reason)
            retryTimer = Task {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                if !Task.isCancelled && self.screen == .offline && !self.manualDisconnect { self.connect() }
            }
        }
    }

    // MARK: Disconnect / forget

    func disconnect() async {
        RunHealth.mark(streaming: false)
        healthWatch?.cancel()
        manualDisconnect = !AppSettings.shared.reconnectAfterManualDisconnect
        connectTask?.cancel()
        retryTimer?.cancel()
        InputSender.shared.releaseAll()
        if privacy.active { _ = try? await agent?.call("privacy.set", ["active": false]) }
        await StreamEngine.shared.stop()
        _ = try? await sunshine?.request("/cancel", https: true, timeout: 3)
        agent?.close()
        agent = nil
        state = .disconnected
        drawerOpen = false
        sheet = nil
        UIApplication.shared.isIdleTimerDisabled = false
        Orientation.request(.portrait)
        screen = .home
    }

    func forgetHost() async {
        if let agent { _ = try? await agent.call("pair.revoke") }
        await disconnect()
        if let h = host { HostStore.remove(id: h.id) }
        host = HostStore.primary
        state = host == nil ? .unpaired : .saved
        screen = host == nil ? .welcome : .home
    }

    func hostPaired(_ h: SavedHost) {
        host = h
        HostStore.save(h)
        state = .saved
        manualDisconnect = false
        attempt = 0
        connect(userInitiated: true)
    }

    static var deviceName: String {
        // Stable, unique per install so the PC can tell devices apart.
        let id = (try? ClientIdentity.shared().uniqueId.prefix(4)) ?? "0000"
        return "Orion \(UIDevice.current.name) \(id)"
    }

    // MARK: Control mode / orientation

    func setMode(_ m: ControlMode) {
        Log.info("mode: \(controlMode) -> \(m)")
        InputSender.shared.releaseAll()
        controlMode = m
        drawerOpen = false
        Orientation.request(m == .touch ? .landscape : .portrait)
    }

    // MARK: Agent events & commands

    private func handleAgentEvent(_ h: [String: Any]) {
        switch h["t"] as? String {
        case "event.privacy": if let a = h["active"] as? Bool { privacy.active = a }
        case "privacy.state": privacy.update(h)
        case "display.state", "event.display": display.update(h); if h["rolledBack"] as? Bool == true { Task { await refreshDisplay() } }
        case "audio.state": audio.update(h)
        case "event.transfer": break
        default: break
        }
    }

    func power(_ action: String) async throws {
        guard let agent else { throw AgentError.closed }
        _ = try await agent.call("power.action", ["action": action])
        Haptics.success()
        if action != "lock" {
            await disconnect()
            statusText = "\(hostName): \(action) requested"
        }
    }

    func refreshDisplay() async {
        guard let agent, let s = try? await agent.call("display.get") else { return }
        display.update(s)
    }

    func setDisplayMode(_ mode: String) async throws {
        guard let agent else { throw AgentError.closed }
        let r = try await agent.call("display.set", ["mode": mode], timeout: 15)
        display.update(r)
        // The stream is still alive if we got here: confirm so Windows keeps the change.
        StreamEngine.shared.video.layer.sampleBufferRenderer.flush()
        LiRequestIdrFrame()
        let c = try await agent.call("display.confirm")
        display.update(c)
    }

    func setPrivacy(_ on: Bool) async throws {
        guard let agent else { throw AgentError.closed }
        let r = try await agent.call("privacy.set", ["active": on], timeout: 15)
        privacy.update(r)
        LiRequestIdrFrame()
    }

    func refreshPrivacy() async {
        guard let agent, let r = try? await agent.call("privacy.get") else { return }
        privacy.update(r)
    }

    func refreshAudio() async {
        guard let agent, let r = try? await agent.call("audio.get") else { return }
        audio.update(r)
    }

    func setAudio(volume: Double? = nil, muted: Bool? = nil) async {
        guard let agent else { return }
        var f: [String: Any] = [:]
        if let volume { f["volume"] = volume }
        if let muted { f["muted"] = muted }
        if let r = try? await agent.call("audio.set", f) { audio.update(r) }
    }

    /// Output changes between iPhone and PC need a quick stream relaunch (Sunshine decides host
    /// playback at launch); laptop-only just stops local playback.
    func applyAudioOutput(_ out: AudioOutput) async {
        AppSettings.shared.audioOutput = out
        StreamEngine.shared.audio.playLocally = out != .laptop
        guard state == .streaming, let h = host, let r = route else { return }
        await StreamEngine.shared.stop()
        _ = try? await sunshine?.request("/cancel", https: true, timeout: 3)
        state = .negotiating
        do { try await startStream(host: h, ip: r.ip, remote: r.kind == .internet) } catch { scheduleRetry(.other(error.localizedDescription)) }
    }

    func setEncoder(_ e: HostEncoder) async throws {
        guard let agent else { throw AgentError.closed }
        _ = try await agent.call("sunshine.configure", ["encoder": e.rawValue])
        sunshineEncoder = e
    }

    func trustedDevices() async -> [[String: Any]] {
        guard let agent, let r = try? await agent.call("devices.list") else { return [] }
        return r["devices"] as? [[String: Any]] ?? []
    }

    func revokeDevice(_ fp: String) async {
        _ = try? await agent?.call("devices.revoke", ["fingerprint": fp])
    }

    // MARK: Stats overlay + adaptive quality

    private func startStatsWatch() {
        statsWatch?.cancel()
        statsWatch = Task { [weak self] in
            var prevVideo = StreamEngine.shared.video.snapshot
            var prevRtp = RTP_VIDEO_STATS()
            LiGetRTPVideoStats(&prevRtp)
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, self.state == .streaming, StreamEngine.shared.running else { return }
                let v = StreamEngine.shared.video.snapshot
                var rtp = RTP_VIDEO_STATS()
                LiGetRTPVideoStats(&rtp)
                self.sampleLink(video: v, prev: prevVideo, rtp: rtp, prevRtp: prevRtp)
                prevVideo = v
                prevRtp = rtp
                tick += 1
                if tick == 1 || (tick % 10 == 0 && AppSettings.shared.showStats) { await self.refreshNetInfo() }
            }
        }
    }

    private func sampleLink(video v: VideoStats, prev p: VideoStats, rtp: RTP_VIDEO_STATS, prevRtp: RTP_VIDEO_STATS) {
        let shown = max(0, v.framesShown - p.framesShown)
        let lost = max(0, v.lostFrames - p.lostFrames)
        let drops = max(0, v.queueDrops - p.queueDrops)
        let bytes = max(0, v.bytesReceived - p.bytesReceived)
        let packets = rtp.packetCountVideo >= prevRtp.packetCountVideo ? rtp.packetCountVideo - prevRtp.packetCountVideo : 0
        let repaired = rtp.packetCountFecRecovered >= prevRtp.packetCountFecRecovered
            ? rtp.packetCountFecRecovered - prevRtp.packetCountFecRecovered : 0
        let lossPct = packets > 0 ? Double(repaired) / Double(packets) * 100 : 0
        let rtt = StreamEngine.shared.networkRtt.map { Double($0.rtt) }

        var s = LinkStats()
        s.rttMs = rtt.map { Int($0.rounded()) }
        // Glass-to-glass estimate: PC capture+encode, one-way network, iPhone receive+decode.
        if let rtt { s.latencyMs = Int((v.hostLatencyMs + rtt / 2 + v.pipelineMs).rounded()) }
        s.fps = shown
        s.mbps = Double(bytes) * 8 / 1_000_000
        s.lossPct = lossPct
        s.lostFrames = lost
        s.decodeMs = v.decodeMs
        if let cfg = streamConfig {
            s.targetFps = cfg.fps
            s.targetMbps = Double(cfg.bitrateKbps) / 1000
            s.quality = "\(cfg.height)p\(cfg.fps) \(StreamEngine.shared.video.codecName)"
        }
        s.lowered = AppSettings.shared.adaptiveQuality && (adaptive?.level ?? 0) > 0
        s.band = bandText()
        linkStats = s
        if lost > 0 || drops > 0 || lossPct >= 2 {
            Log.info("link: \(shown) fps, \(lost) lost frames, \(drops) decoder drops, \(String(format: "%.1f", lossPct))% packets repaired, rtt \(s.rttMs ?? -1) ms")
        }

        guard AppSettings.shared.adaptiveQuality, !adjustingQuality, var a = adaptive else { return }
        let sample = LinkSample(rttMs: rtt, framesShown: shown, lostFrames: lost, packetLossPct: lossPct,
                                poorConnection: poorConnection, queueDrops: drops)
        let change = a.observe(sample, now: ProcessInfo.processInfo.systemUptime)
        adaptive = a
        if let step = change {
            let level = a.level
            Task { await self.switchQuality(to: step, level: level) }
        }
    }

    private func switchQuality(to step: QualityStep, level: Int) async {
        guard state == .streaming, let h = host, let r = route else { return }
        qualityOverride = level == 0 ? nil : step
        Log.info("adaptive quality: level \(level) -> \(step.label)")
        statusText = level == 0 ? "Wi-Fi is clear again: back to full quality…" : "Wi-Fi is busy: lowering quality to \(step.label)…"
        await relaunchStream(host: h, route: r)
    }

    /// Applies changed stream settings (frame rate, codec, resolution, bitrate) right away.
    func applyStreamSettings() async {
        adaptive = nil
        qualityOverride = nil
        guard state == .streaming, let h = host, let r = route else { return }
        statusText = "Applying stream settings…"
        await relaunchStream(host: h, route: r)
    }

    /// Turning adaptive quality off while the stream is lowered goes straight back to full quality.
    func adaptiveQualityChanged(_ on: Bool) async {
        if !on && qualityOverride != nil { await applyStreamSettings() }
    }

    /// Restarts only the video/audio stream (the control channel stays up). Sunshine can't change
    /// bitrate or frame rate inside a running stream, so this is how quality changes take effect.
    private func relaunchStream(host h: SavedHost, route r: Route) async {
        adjustingQuality = true
        statsWatch?.cancel()
        await StreamEngine.shared.stop()
        state = .negotiating
        do {
            try await startStream(host: h, ip: r.ip, remote: r.kind == .internet)
        } catch {
            adjustingQuality = false
            scheduleRetry(.other(error.localizedDescription))
        }
    }

    private func refreshNetInfo() async {
        guard let agent, let r = try? await agent.call("net.status", timeout: 4) else { return }
        netInfo = r
        linkStats.band = bandText()
        if let pub = r["publicNetwork"] as? Bool, pub {
            Log.warn("PC says its network is Public: Windows Firewall may block parts of the stream")
        }
    }

    /// What the iPhone is connected through. The hotspot band is exact (the iPhone is on the PC's
    /// own access point); on a router it's the PC's Wi-Fi band, usually the same network.
    private func bandText() -> String {
        guard let r = route else { return "" }
        if r.kind == .internet { return "Internet" }
        if r.ip.hasPrefix("192.168.137."), let hs = netInfo["hotspot"] as? [String: Any], hs["on"] as? Bool == true {
            let b = hs["band"] as? String ?? ""
            return b.isEmpty ? "PC hotspot" : "PC hotspot \(b)"
        }
        if let w = netInfo["wifi"] as? [String: Any], w["connected"] as? Bool == true, let b = w["band"] as? String, !b.isEmpty {
            return "Wi-Fi \(b) (PC)"
        }
        return netInfo.isEmpty ? "Local network" : "PC on cable"
    }

    var diagnostics: String {
        var parts: [String] = []
        if let r = route { parts.append(r.kind == .lan ? "LAN" : "Internet") }
        if let rtt = StreamEngine.shared.networkRtt { parts.append("\(rtt.rtt) ms RTT") }
        let fps = StreamEngine.shared.video.measuredFps
        if fps > 0 { parts.append("\(Int(fps.rounded())) fps") }
        if let cfg = streamConfig { parts.append("\(cfg.bitrateKbps / 1000) Mbps") }
        return parts.joined(separator: " · ")
    }
}

enum SheetKind: String, Identifiable {
    case shortcuts, power, display, audio, transfer, privacy, settings, help
    var id: String { rawValue }
}

struct PrivacyState {
    var supported = false
    var active = false
    var reason: String?
    mutating func update(_ h: [String: Any]) {
        if let s = h["supported"] as? Bool { supported = s }
        if let a = h["active"] as? Bool { active = a }
        reason = h["reason"] as? String
    }
}

struct DisplayInfo: Identifiable, Equatable {
    let id: String
    let name: String
    let isInternal: Bool
    let isVirtual: Bool
    let active: Bool
    let width: Int, height: Int, refreshHz: Int
    let modes: [Mode]
    struct Mode: Hashable { let w: Int, h: Int, hz: Int }
}

struct DisplayState {
    var mode = "unknown"
    var displays: [DisplayInfo] = []
    var externalCount = 0
    var loaded = false
    mutating func update(_ h: [String: Any]) {
        if let m = h["mode"] as? String { mode = m }
        if let e = h["externalCount"] as? Int { externalCount = e }
        if let arr = h["displays"] as? [[String: Any]] {
            displays = arr.map { d in
                let modes = (d["modes"] as? [[String: Any]] ?? []).map {
                    DisplayInfo.Mode(w: $0["w"] as? Int ?? 0, h: $0["h"] as? Int ?? 0, hz: $0["hz"] as? Int ?? 0)
                }
                return DisplayInfo(id: d["id"] as? String ?? UUID().uuidString, name: d["name"] as? String ?? "Display",
                                   isInternal: d["internal"] as? Bool ?? false, isVirtual: d["virtual"] as? Bool ?? false,
                                   active: d["active"] as? Bool ?? false, width: d["width"] as? Int ?? 0,
                                   height: d["height"] as? Int ?? 0, refreshHz: d["refreshHz"] as? Int ?? 0, modes: modes)
            }
            loaded = true
        }
    }
}

struct AudioState {
    var supported = false
    var device = ""
    var volume = 0.0
    var muted = false
    mutating func update(_ h: [String: Any]) {
        if let s = h["supported"] as? Bool { supported = s }
        if let d = h["device"] as? String { device = d }
        if let v = h["volume"] as? Double { volume = v }
        if let m = h["muted"] as? Bool { muted = m }
    }
}

/// Numbers shown by the stats overlay. All measured, none estimated except `latencyMs` (sum of
/// the measured parts, labelled "≈").
struct LinkStats: Equatable {
    var rttMs: Int?
    var latencyMs: Int?
    var fps = 0
    var targetFps = 0
    var mbps = 0.0
    var targetMbps = 0.0
    var lossPct = 0.0
    var lostFrames = 0
    var decodeMs = 0.0
    var band = ""
    var quality = ""
    var lowered = false
}
