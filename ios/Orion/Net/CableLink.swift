import Foundation
import Network

/// What the UI shows about the USB cable link.
@Observable
@MainActor
final class CableStatus {
    static let shared = CableStatus()
    /// The PC's Orion has a tunnel to this app over the cable: transfers go through the cable.
    var available = false
    /// Negotiated USB speed reported by the PC (480 = USB 2, 5000/10000 = USB 3). 0 = unknown.
    var linkMbps = 0
    /// What the PC reports about USB (over Wi-Fi), to explain why the cable isn't working:
    /// nil = unknown; else whether Apple's USB service runs and whether it sees this iPhone.
    var pcService: Bool?
    var pcSeesPhone: Bool?
    /// Applied update counter: cable updates arrive from a background queue and must not be
    /// applied out of order (a stale "not connected" after "connected").
    var seq = 0

    var speedText: String {
        switch linkMbps {
        case 0: return ""
        case ..<1000: return "USB 2 · \(linkMbps) Mbit/s"
        default: return "USB 3 · \(linkMbps / 1000) Gbit/s"
        }
    }
}

/// USB cable link. With the iPhone plugged into the PC, the PC's Orion opens TCP connections to this
/// app through Apple's usbmux service (the channel iTunes and Xcode use; only a computer this iPhone
/// trusts can open it) on port 47901, and keeps two spare ones ready. Our own AgentClient connects
/// to 127.0.0.1:47902; each such connection is piped into a spare tunnel. The usual TLS session with
/// the PC's pinned certificate runs end to end through the pipe, so the cable is as secure as Wi-Fi.
/// Both listeners accept loopback connections only.
final class CableLink: @unchecked Sendable {
    static let shared = CableLink()
    static let tunnelPort: UInt16 = 47901
    static let localPort: UInt16 = 47902

    private let q = DispatchQueue(label: "orion.cable", qos: .userInitiated)
    private var tunnelListener: NWListener?
    private var localListener: NWListener?
    private var spares: [NWConnection] = []                   // tunnels from the PC, unused
    private var waiting: [NWConnection] = []                  // local connections waiting for a tunnel
    private var partner: [ObjectIdentifier: NWConnection] = [:]
    private var inflight: [ObjectIdentifier: Int] = [:]           // bytes read but not yet handed to the partner
    private var stalled = Set<ObjectIdentifier>()                  // waiting for inflight to drop
    private static let maxInflight = 8 << 20
    private var running = false

    func start() { q.async { self.startLocked() } }

    private func startLocked() {
        guard !running else { return }
        running = true
        tunnelListener = listen(on: Self.tunnelPort) { [weak self] c in self?.acceptTunnel(c) }
        localListener = listen(on: Self.localPort) { [weak self] c in self?.acceptLocal(c) }
        Log.info("cable: waiting for the PC over USB")
    }

    /// Listener restarts (e.g. after iOS suspended the app and the sockets died).
    private func restartLocked() {
        tunnelListener?.cancel()
        localListener?.cancel()
        tunnelListener = nil
        localListener = nil
        running = false
        for c in spares + waiting { c.cancel() }
        spares.removeAll()
        waiting.removeAll()
        publish()
        startLocked()
    }

    private func listen(on port: UInt16, _ onConnection: @escaping (NWConnection) -> Void) -> NWListener? {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        guard let p = NWEndpoint.Port(rawValue: port), let l = try? NWListener(using: params, on: p) else {
            Log.warn("cable: can't listen on port \(port)")
            return nil
        }
        l.newConnectionHandler = onConnection
        l.stateUpdateHandler = { [weak self] st in
            if case .failed(let e) = st {
                Log.warn("cable: listener \(port) failed (\(e)); restarting")
                self?.q.asyncAfter(deadline: .now() + 2) { self?.restartLocked() }
            }
        }
        l.start(queue: q)
        return l
    }

    // MARK: tunnels from the PC

    private func acceptTunnel(_ c: NWConnection) {
        c.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c else { return }
            switch st {
            case .ready:
                self.spares.append(c)
                self.publish()
                self.pump(c)  // also notices an unplugged cable while the tunnel is still spare
                self.serveWaiting()
            case .failed, .cancelled:
                self.drop(c)
            default: break
            }
        }
        c.start(queue: q)
    }

    // MARK: local connections (our own AgentClient)

    private func acceptLocal(_ c: NWConnection) {
        c.stateUpdateHandler = { [weak self, weak c] st in
            guard let self, let c else { return }
            switch st {
            case .ready:
                self.waiting.append(c)
                self.serveWaiting()
                // No tunnel within 3 s: the cable isn't really there (the caller falls back to Wi-Fi).
                self.q.asyncAfter(deadline: .now() + 3) { [weak self, weak c] in
                    guard let self, let c, self.waiting.contains(where: { $0 === c }) else { return }
                    self.drop(c)
                }
            case .failed, .cancelled:
                self.drop(c)
            default: break
            }
        }
        c.start(queue: q)
    }

    private func serveWaiting() {
        while !waiting.isEmpty, !spares.isEmpty {
            let local = waiting.removeFirst()
            let tunnel = spares.removeLast()
            partner[ObjectIdentifier(local)] = tunnel
            partner[ObjectIdentifier(tunnel)] = local
            pump(local)
        }
        publish()
    }

    /// Copies everything from `src` to its partner. Reading continues while earlier data is still
    /// being handed over (up to 8 MB per direction), so the cable never sits idle between chunks;
    /// above that, reading pauses until the other side catches up (back-pressure, bounded memory).
    private func pump(_ src: NWConnection) {
        src.receive(minimumIncompleteLength: 1, maximumLength: 2 << 20) { [weak self] data, _, done, error in
            guard let self else { return }
            let id = ObjectIdentifier(src)
            if let data, !data.isEmpty {
                guard let dst = self.partner[id] else {
                    self.drop(src)  // the PC never speaks first on a spare tunnel
                    return
                }
                let n = data.count
                self.inflight[id, default: 0] += n
                dst.send(content: data, completion: .contentProcessed { [weak self] e in
                    guard let self else { return }
                    if let left = self.inflight[id] { self.inflight[id] = left - n }
                    if e != nil || done {
                        self.drop(src)
                        return
                    }
                    if self.stalled.remove(id) != nil { self.pump(src) }
                })
                if done { return }
                if self.inflight[id, default: 0] < Self.maxInflight { self.pump(src) } else { self.stalled.insert(id) }
                return
            }
            if done || error != nil { self.drop(src) } else { self.pump(src) }
        }
    }

    private func drop(_ c: NWConnection) {
        let id = ObjectIdentifier(c)
        inflight.removeValue(forKey: id)
        stalled.remove(id)
        spares.removeAll { $0 === c }
        waiting.removeAll { $0 === c }
        if let other = partner.removeValue(forKey: id) {
            partner.removeValue(forKey: ObjectIdentifier(other))
            other.cancel()
        }
        c.cancel()
        publish()
    }

    private var publishSeq = 0

    /// Back in the foreground with no cable link: the listeners may have died while iOS had the
    /// app suspended. Start them again so the PC can reconnect.
    func refresh() {
        q.async {
            guard self.spares.isEmpty, self.partner.isEmpty else { return }
            Log.info("cable: refreshing the USB listeners")
            self.restartLocked()
        }
    }

    private func publish() {
        let avail = !spares.isEmpty || !partner.isEmpty
        publishSeq += 1
        let seq = publishSeq
        Task { @MainActor in
            guard seq > CableStatus.shared.seq else { return }  // an older update arrived late
            CableStatus.shared.seq = seq
            if CableStatus.shared.available != avail {
                CableStatus.shared.available = avail
                Log.info(avail ? "cable: PC connected over USB" : "cable: no USB link")
                if avail { SessionModel.shared.transfers.connectionAvailable() }
            }
        }
    }
}
