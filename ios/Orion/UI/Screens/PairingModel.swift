import CryptoKit
import Foundation
import Observation

/// One pairing flow pairs both channels: the Orion Agent (mutual TLS trust) and Sunshine
/// (Moonlight PIN pairing driven by the agent). See docs/ARCHITECTURE.md §3.
@Observable
@MainActor
final class PairingModel {
    enum Step: Equatable {
        case scan, manual, connecting(String), confirm(String), finishing, failed(String)
    }

    var step: Step = .scan
    private var client: AgentClient?
    private var task: Task<Void, Never>?

    struct Invite {
        var name: String
        var hostId: String?
        var addresses: [String]
        var port: Int
        var fingerprint: String?
        var nonce: String
    }

    nonisolated static func parse(_ s: String) -> Invite? {
        guard let c = URLComponents(string: s), c.scheme == "orion", c.host == "pair" else { return nil }
        var q: [String: String] = [:]
        for i in c.queryItems ?? [] { q[i.name] = i.value ?? "" }
        guard q["v"] == "1", let k = q["k"], let fp = q["fp"], fp.count == 64, let a = q["a"] else { return nil }
        let addrs = a.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        guard !addrs.isEmpty else { return nil }
        return Invite(name: q["n"] ?? "PC", hostId: q["id"], addresses: addrs, port: Int(q["p"] ?? "") ?? 47900,
                      fingerprint: fp.lowercased(), nonce: k)
    }

    func scanned(_ text: String) {
        guard case .scan = step else { return }
        guard let inv = PairingModel.parse(text) else {
            step = .failed("That QR code isn't an Orion pairing code. Use the one shown by Orion on your PC.")
            return
        }
        Haptics.tap()
        start(inv)
    }

    func manual(code: String, address: String) {
        let addr = address.trimmingCharacters(in: .whitespaces)
        // Same normalization as the agent (Crockford base32: O→0, I/L→1).
        let c = String(code.uppercased().filter { $0.isLetter || $0.isNumber }.map { ch -> Character in
            switch ch {
            case "O": return "0"
            case "I", "L": return "1"
            default: return ch
            }
        })
        guard c.count == 8, !addr.isEmpty else {
            step = .failed("Enter the 8-character code and the PC address shown in the pairing window.")
            return
        }
        start(Invite(name: addr, hostId: nil, addresses: [addr], port: 47900, fingerprint: nil, nonce: c))
    }

    func cancel() {
        task?.cancel()
        client?.close()
        client = nil
        step = .scan
    }

    private func start(_ inv: Invite) {
        task?.cancel()
        task = Task { await run(inv) }
    }

    private func run(_ inv: Invite) async {
        step = .connecting("Contacting \(inv.name)…")
        do {
            let identity = try ClientIdentity.shared()
            var connected: AgentClient?
            var lastErr: Error = AgentError(code: "unreachable", message: "Couldn't reach the PC. Check both devices are on the same Wi-Fi (or Tailscale).")
            for a in inv.addresses {
                do {
                    connected = try await AgentClient.connect(host: a, port: inv.port, fingerprint: inv.fingerprint, role: .pairing, timeout: 4)
                    break
                } catch let e as AgentError where e.code == AgentError.localNetworkDenied.code {
                    // First run: give the user time to answer iOS's Local Network prompt, then continue.
                    step = .connecting("Tap Allow when iPhone asks to find devices on your network…")
                    do {
                        connected = try await AgentClient.connect(host: a, port: inv.port, fingerprint: inv.fingerprint, role: .pairing, timeout: 30)
                        break
                    } catch { lastErr = error }
                } catch { lastErr = error }
                try Task.checkCancellation()
            }
            guard let c = connected, let agentFp = c.observedFingerprint else { throw lastErr }
            client = c
            let deviceName = SessionModel.deviceName

            let timedOut = Flag()
            // Wait for the PC's decision (pair.ok / error arrive as events after pair.pending).
            let decision = AsyncThrowingStream<[String: Any], Error> { cont in
                c.onEvent = { h, _ in
                    let t = h["t"] as? String
                    if t == "pair.ok" { cont.yield(h); cont.finish() }
                    if t == "error" { cont.finish(throwing: AgentError(code: "auth", message: h["message"] as? String ?? "Declined on the PC.")) }
                }
                c.onClose = { _ in
                    cont.finish(throwing: AgentError(code: "closed", message: timedOut.value
                        ? "Pairing wasn't confirmed on the PC in time. Open the pairing window on the PC and try again."
                        : "The PC closed the pairing connection. Open the pairing window on the PC and try again."))
                }
            }
            let pending = try await c.call("pair.request", ["nonce": inv.nonce, "deviceName": deviceName, "deviceId": identity.uniqueId],
                                           timeout: 10)
            let sas = pending["sas"] as? String ?? ""
            // Both sides derive the code from both certificates + the one-time code: a mismatch means
            // someone is in the middle, so we stop.
            let local = PairingModel.sas(agentFp: agentFp, clientFp: identity.fingerprint, nonce: inv.nonce)
            guard sas == local else { throw AgentError(code: "pin", message: "Security codes don't match. Pairing stopped.") }
            step = .confirm(sas)

            var ok: [String: Any]?
            let timeout = Task {
                try? await Task.sleep(nanoseconds: 75_000_000_000)
                guard !Task.isCancelled else { return }
                timedOut.value = true
                c.close()
            }
            for try await h in decision { ok = h }
            timeout.cancel()
            guard let ok, let pin = ok["sunshinePin"] as? String, let hostId = ok["hostId"] as? String else {
                throw AgentError(code: "auth", message: "Pairing was not completed on the PC.")
            }
            step = .finishing
            let ip = c.remoteIP ?? inv.addresses[0]
            let hostName = ok["hostName"] as? String ?? inv.name
            c.close()
            client = nil

            // Sunshine pairing with the PIN the agent is entering for us right now.
            // The PC already trusts this iPhone at this point, so a hiccup here must not undo pairing:
            // if it fails, the stream is re-paired automatically over the trusted channel on connect.
            let http = SunshineHTTP(host: ip, httpPort: 47989, httpsPort: 47984, pinnedCert: nil, identity: identity)
            var sunshineCert: Data?
            do {
                sunshineCert = try await MoonlightPairing.pair(http: http, pin: pin, deviceName: deviceName, identity: identity).serverCertDER
            } catch is CancellationError {
                http.invalidate()
                throw CancellationError()
            } catch {
                Log.warn("Sunshine pairing deferred: \(error.localizedDescription)")
            }
            http.invalidate()
            try Task.checkCancellation()

            var addresses = inv.addresses
            if !addresses.contains(ip) { addresses.insert(ip, at: 0) }
            let host = SavedHost(id: hostId, name: hostName, agentFingerprint: agentFp, agentPort: inv.port, addresses: addresses,
                                 tailscaleName: nil, sunshineCertDER: sunshineCert)
            Haptics.success()
            SessionModel.shared.hostPaired(host)
            step = .scan
        } catch is CancellationError {
            step = .scan
        } catch {
            client?.close()
            client = nil
            Haptics.warning()
            Log.warn("pairing failed: \(error)")
            step = .failed(PairingModel.friendly(error))
        }
    }

    /// Turns protocol-level errors into instructions the user can act on.
    nonisolated static func friendly(_ error: Error) -> String {
        if let e = error as? AgentError {
            let m = e.message.lowercased()
            if m.contains("not paired") {
                return "The pairing window on the PC is closed. Open Orion on the PC (tray icon › Pair new device) and scan the new code."
            }
            if m.contains("invalid or expired") {
                return "This pairing code has expired or was already used. Show a new code on the PC and scan it again."
            }
            if m.contains("declined") { return "Pairing was declined on the PC." }
        }
        return error.localizedDescription
    }

    private final class Flag: @unchecked Sendable { var value = false }

    /// Must match crypto::pairingSas in the agent.
    nonisolated static func sas(agentFp: String, clientFp: String, nonce: String) -> String {
        let d = SHA256.hash(data: Data("orion-sas-v1|\(agentFp)|\(clientFp)|\(nonce)".utf8))
        let b = Array(d)
        let v = UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
        return String(format: "%06u", v % 1_000_000)
    }
}
