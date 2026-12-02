import CryptoKit
import Foundation
import Network
import Security

struct AgentError: Error, LocalizedError, Equatable {
    let code: String
    let message: String
    var errorDescription: String? { message }

    static let timeout = AgentError(code: "timeout", message: "The PC did not respond in time.")
    static let closed = AgentError(code: "closed", message: "The connection to the PC was closed.")
    static let pinMismatch = AgentError(code: "pin", message: "This PC's security certificate does not match the paired PC.")
    static let localNetworkDenied = AgentError(code: "localNetworkDenied",
                                               message: "Local Network access is off for Orion (Settings › Privacy & Security › Local Network).")
}

private final class FingerprintBox { var value: String? }

/// Mutually authenticated TLS connection to the Orion Agent (docs/PROTOCOL.md).
/// All mutable state is confined to `queue`.
final class AgentClient {
    enum Role: String { case control, files, pairing }

    let host: String
    let port: UInt16
    let role: Role
    /// Fingerprint the server certificate must match; nil = trust-on-first-use (manual pairing,
    /// protected by the 6-digit code comparison).
    let expectedFingerprint: String?
    private let fingerprintBox: FingerprintBox
    var observedFingerprint: String? { fingerprintBox.value }
    private(set) var hello: [String: Any] = [:]
    private(set) var handshakeMs: Double = 0
    private(set) var remoteIP: String?

    var onEvent: ((_ header: [String: Any], _ body: Data) -> Void)?
    var onClose: ((Error?) -> Void)?

    private let conn: NWConnection
    private let queue: DispatchQueue
    private var buffer = Data()
    private var nextId: Int64 = 1
    private var pending: [Int64: (Result<[String: Any], Error>) -> Void] = [:]
    private var closed = false
    private var pingTimer: DispatchSourceTimer?
    var sid: String { hello["sid"] as? String ?? "" }

    private init(endpoint: NWEndpoint, label: String, port: UInt16, role: Role, fingerprint: String?, identity: ClientIdentity) {
        self.host = label
        self.port = port
        self.role = role
        let expected = fingerprint?.lowercased()
        expectedFingerprint = expected
        let q = DispatchQueue(label: "orion.agent.\(role.rawValue)", qos: role == .files ? .utility : .userInteractive)
        queue = q
        let box = FingerprintBox()
        fingerprintBox = box

        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        if let local = sec_identity_create(identity.secIdentity) {
            sec_protocol_options_set_local_identity(sec, local)
        }
        sec_protocol_options_set_verify_block(sec, { _, trust, complete in
            let secTrust = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(secTrust) as? [SecCertificate], let leaf = chain.first else {
                complete(false)
                return
            }
            let fp = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
            box.value = fp
            complete(expected == nil || expected == fp)  // pinning: CA trust is irrelevant here
        }, q)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 4
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        let params = NWParameters(tls: tls, tcp: tcp)
        params.serviceClass = role == .files ? .responsiveData : .interactiveVideo
        conn = NWConnection(to: endpoint, using: params)
    }

    /// Opens TLS and (except for pairing) performs `hello`. Throws AgentError on failure.
    static func connect(host: String, port: Int = 47900, fingerprint: String?, role: Role,
                        timeout: TimeInterval = 5) async throws -> AgentClient {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { throw AgentError(code: "invalid", message: "Bad port") }
        return try await connect(endpoint: .hostPort(host: NWEndpoint.Host(host), port: p), label: host, port: port,
                                 fingerprint: fingerprint, role: role, timeout: timeout)
    }

    /// Connects to any endpoint (IP/hostname or a Bonjour service).
    static func connect(endpoint: NWEndpoint, label: String, port: Int = 47900, fingerprint: String?, role: Role,
                        timeout: TimeInterval = 5) async throws -> AgentClient {
        let identity = try ClientIdentity.shared()
        let c = AgentClient(endpoint: endpoint, label: label, port: UInt16(clamping: port), role: role, fingerprint: fingerprint,
                            identity: identity)
        let t0 = CFAbsoluteTimeGetCurrent()
        try await c.start(timeout: timeout)
        c.handshakeMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        if role != .pairing {
            let h = try await c.call("hello", ["role": role.rawValue, "app": "Orion iOS",
                                               "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1",
                                               "deviceId": identity.uniqueId], timeout: timeout)
            c.queue.sync { c.hello = h }
            if role == .control { c.startPings() }
        }
        return c
    }

    private func start(timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var resumed = false
            var blockedByPermission = false
            func finish(_ r: Result<Void, Error>) {
                guard !resumed else { return }
                resumed = true
                cont.resume(with: r)
            }
            conn.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    if case .hostPort(let h, _) = self.conn.currentPath?.remoteEndpoint {
                        self.remoteIP = "\(h)".components(separatedBy: "%").first
                    }
                    self.receiveLoop()
                    finish(.success(()))
                case .waiting(let e) where AgentClient.map(e).code == AgentError.localNetworkDenied.code:
                    // iOS may be showing the Local Network prompt right now; the connection continues
                    // by itself once the user taps Allow, so keep waiting until the timeout.
                    blockedByPermission = true
                case .failed(let e), .waiting(let e):
                    if case .tls = e, self.expectedFingerprint != nil, self.observedFingerprint != nil,
                       self.observedFingerprint != self.expectedFingerprint {
                        finish(.failure(AgentError.pinMismatch))
                    } else {
                        finish(.failure(AgentClient.map(e)))
                    }
                    self.shutdown(AgentClient.map(e))
                case .cancelled:
                    finish(.failure(AgentError.closed))
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                if !resumed {
                    let e = blockedByPermission ? AgentError.localNetworkDenied : AgentError.timeout
                    finish(.failure(e))
                    self?.shutdown(e)
                }
            }
        }
    }

    static func map(_ e: NWError) -> AgentError {
        switch e {
        case .posix(let code) where code == .ECONNREFUSED:
            return AgentError(code: "refused", message: "The PC refused the connection (is Orion Agent running?).")
        case .posix(let code) where code == .ENETDOWN:
            return AgentError(code: "unreachable", message: "Your iPhone isn't on Wi-Fi. Connect it to the same Wi-Fi as the PC (or turn on Tailscale) and try again.")
        case .posix(let code) where code == .ENETUNREACH || code == .EHOSTUNREACH || code == .ETIMEDOUT:
            return AgentError(code: "unreachable", message: "The PC is not reachable on this network.")
        case .dns:
            return AgentError(code: "unreachable", message: "The PC's name could not be resolved.")
        case .tls:
            return AgentError(code: "tls", message: "Secure connection failed.")
        default:
            if "\(e)".contains("PolicyDenied") || "\(e)".contains("-65570") {
                return AgentError.localNetworkDenied
            }
            return AgentError(code: "network", message: e.localizedDescription)
        }
    }

    // MARK: - Frames

    private func receiveLoop() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                if !self.drainFrames() { return }
            }
            if isComplete || error != nil {
                self.shutdown(error.map { AgentClient.map($0) } ?? AgentError.closed)
                return
            }
            self.receiveLoop()
        }
    }

    /// Parses complete frames from the buffer. Returns false if the stream is corrupt.
    private func drainFrames() -> Bool {
        while buffer.count >= 6 {
            let b = buffer.startIndex
            let frameLen = Int(buffer[b]) << 24 | Int(buffer[b + 1]) << 16 | Int(buffer[b + 2]) << 8 | Int(buffer[b + 3])
            guard frameLen >= 2, frameLen <= 2 + 65536 + 16 * 1024 * 1024 else {
                shutdown(AgentError(code: "invalid", message: "Corrupt data from PC."))
                return false
            }
            guard buffer.count >= 4 + frameLen else { return true }
            let headerLen = Int(buffer[b + 4]) << 8 | Int(buffer[b + 5])
            guard headerLen > 0, headerLen <= frameLen - 2 else {
                shutdown(AgentError(code: "invalid", message: "Corrupt data from PC."))
                return false
            }
            let headerData = buffer.subdata(in: b + 6 ..< b + 6 + headerLen)
            let body = buffer.subdata(in: b + 6 + headerLen ..< b + 4 + frameLen)
            buffer.removeSubrange(b ..< b + 4 + frameLen)
            guard let header = (try? JSONSerialization.jsonObject(with: headerData)) as? [String: Any] else { continue }
            dispatch(header, body)
        }
        return true
    }

    private func dispatch(_ h: [String: Any], _ body: Data) {
        let type = h["t"] as? String ?? ""
        if let re = (h["re"] as? NSNumber)?.int64Value, let cb = pending.removeValue(forKey: re) {
            if type == "error" {
                cb(.failure(AgentError(code: h["code"] as? String ?? "error", message: h["message"] as? String ?? "Request failed.")))
            } else if !body.isEmpty {
                var withBody = h
                withBody["_body"] = body  // reply payload (e.g. clipboard text), read with `r["_body"] as? Data`
                cb(.success(withBody))
            } else {
                cb(.success(h))
            }
            return
        }
        if type == "error", (h["re"] as? NSNumber)?.int64Value == 0 {  // connection-level rejection
            shutdown(AgentError(code: h["code"] as? String ?? "error", message: h["message"] as? String ?? "Rejected by PC."))
            return
        }
        onEvent?(h, body)
    }

    static func encode(_ header: [String: Any], body: Data?) -> Data? {
        guard let h = try? JSONSerialization.data(withJSONObject: header) else { return nil }
        let bodyLen = body?.count ?? 0
        let frameLen = 2 + h.count + bodyLen
        var out = Data(capacity: 4 + frameLen)
        out.append(contentsOf: [UInt8(frameLen >> 24 & 0xff), UInt8(frameLen >> 16 & 0xff), UInt8(frameLen >> 8 & 0xff), UInt8(frameLen & 0xff)])
        out.append(contentsOf: [UInt8(h.count >> 8 & 0xff), UInt8(h.count & 0xff)])
        out.append(h)
        if let body { out.append(body) }
        return out
    }

    // MARK: - API

    /// Sends a request and waits for its response (or AgentError).
    func call(_ type: String, _ fields: [String: Any] = [:], body: Data? = nil, timeout: TimeInterval = 10) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { cont in
            queue.async {
                guard !self.closed else {
                    cont.resume(throwing: AgentError.closed)
                    return
                }
                let id = self.nextId
                self.nextId += 1
                var h = fields
                h["t"] = type
                h["v"] = 1
                h["id"] = id
                if !self.sid.isEmpty, h["sid"] == nil { h["sid"] = self.sid }
                var done = false
                self.pending[id] = { r in
                    guard !done else { return }
                    done = true
                    cont.resume(with: r)
                }
                guard let frame = AgentClient.encode(h, body: body) else {
                    self.pending.removeValue(forKey: id)?(.failure(AgentError(code: "invalid", message: "Bad request")))
                    return
                }
                self.conn.send(content: frame, completion: .contentProcessed { _ in })
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    self.pending.removeValue(forKey: id)?(.failure(AgentError.timeout))
                }
            }
        }
    }

    /// Fire-and-forget message that waits until the bytes are handed to the network stack
    /// (natural back-pressure for file chunks, keeps memory bounded).
    func send(_ type: String, _ fields: [String: Any] = [:], body: Data? = nil) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.closed else {
                    cont.resume(throwing: AgentError.closed)
                    return
                }
                var h = fields
                h["t"] = type
                h["v"] = 1
                guard let frame = AgentClient.encode(h, body: body) else {
                    cont.resume(throwing: AgentError(code: "invalid", message: "Bad request"))
                    return
                }
                self.conn.send(content: frame, completion: .contentProcessed { err in
                    if let err { cont.resume(throwing: AgentClient.map(err)) } else { cont.resume() }
                })
            }
        }
    }

    private func startPings() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            Task {
                do { _ = try await self.call("ping", timeout: 8) } catch { self.queue.async { self.shutdown(AgentError.timeout) } }
            }
        }
        t.resume()
        pingTimer = t
    }

    var isOpen: Bool { queue.sync { !closed } }

    func close() { queue.async { self.shutdown(nil) } }
    /// The connection has ended (closed by either side or failed).
    var isClosed: Bool { queue.sync { closed } }

    private func shutdown(_ error: Error?) {
        guard !closed else { return }
        closed = true
        pingTimer?.cancel()
        pingTimer = nil
        conn.cancel()
        let waiting = pending
        pending.removeAll()
        for (_, cb) in waiting { cb(.failure(error ?? AgentError.closed)) }
        onClose?(error)
    }
}
