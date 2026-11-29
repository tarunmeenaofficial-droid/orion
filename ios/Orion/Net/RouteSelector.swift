import Foundation
import Network

struct Route: Equatable {
    enum Kind: String { case lan, internet }
    let kind: Kind
    let address: String   // what we dialed (IP, MagicDNS name or Bonjour service)
    let ip: String        // resolved peer IP used for Sunshine and the stream
    let handshakeMs: Double
}

/// Finds the paired PC on the LAN (Bonjour + last-known IPs) and over the Internet (Tailscale),
/// proving each candidate with a real pinned-TLS handshake (host reachability, not "Internet up").
enum RouteSelector {
    struct Candidate {
        let kind: Route.Kind
        let label: String
        let endpoint: NWEndpoint
    }

    /// Bonjour lookup for this host's `_orion._tcp` instance (matched by host ID in TXT).
    static func discover(hostId: String, timeout: TimeInterval = 1.5) async -> NWEndpoint? {
        await withCheckedContinuation { (cont: CheckedContinuation<NWEndpoint?, Never>) in
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_orion._tcp", domain: nil), using: .tcp)
            let q = DispatchQueue(label: "orion.bonjour")
            var done = false
            func finish(_ e: NWEndpoint?) {
                guard !done else { return }
                done = true
                browser.cancel()
                cont.resume(returning: e)
            }
            browser.browseResultsChangedHandler = { results, _ in
                for r in results {
                    if case .bonjour(let txt) = r.metadata, txt["id"] == hostId { finish(r.endpoint); return }
                }
            }
            browser.stateUpdateHandler = { state in
                if case .failed = state { finish(nil) }
            }
            browser.start(queue: q)
            q.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    static let hotspotAddress = "192.168.137.1"

    static func candidates(for host: SavedHost, bonjour: NWEndpoint?) -> [Candidate] {
        let port = NWEndpoint.Port(rawValue: UInt16(clamping: host.agentPort))!
        var lan: [Candidate] = []
        if let b = bonjour { lan.append(Candidate(kind: .lan, label: "Bonjour", endpoint: b)) }
        for a in host.lanAddresses { lan.append(Candidate(kind: .lan, label: a, endpoint: .hostPort(host: .init(a), port: port))) }
        // The PC's own Windows Mobile Hotspot always uses 192.168.137.1: lets the iPhone find the PC
        // when joined to the laptop's hotspot (no router, no internet) even before it learned that address.
        if !host.lanAddresses.contains(hotspotAddress) {
            lan.append(Candidate(kind: .lan, label: hotspotAddress, endpoint: .hostPort(host: .init(hotspotAddress), port: port)))
        }
        let net = host.internetAddresses.map { Candidate(kind: .internet, label: $0, endpoint: .hostPort(host: .init($0), port: port)) }
        return lan + net
    }

    /// Probes all candidates in parallel and picks one according to the preference.
    /// Returns the connected control client for the winner; losers are closed.
    static func connect(host: SavedHost, preference: RoutePreference, allowInternet: Bool = true,
                        allowLan: Bool = true) async throws -> (AgentClient, Route) {
        let bonjour = allowLan ? await discover(hostId: host.id) : nil
        var cands = candidates(for: host, bonjour: bonjour)
        if !allowInternet { cands.removeAll { $0.kind == .internet } }
        if !allowLan { cands.removeAll { $0.kind == .lan } }
        guard !cands.isEmpty else {
            throw AgentError(code: "unreachable", message: "No known address for \(host.name). Pair again or add its Tailscale name in Settings.")
        }
        // Race all candidates without waiting for slow failures: the preferred kind wins as soon
        // as it succeeds; otherwise we wait briefly for alternatives. Late winners are closed.
        let collector = ProbeCollector(total: cands.count, preferred: preference == .lanFirst ? .lan : (preference == .internetFirst ? .internet : nil))
        for c in cands {
            Task.detached(priority: .userInitiated) {
                do {
                    let client = try await AgentClient.connect(endpoint: c.endpoint, label: c.label, port: host.agentPort,
                                                               fingerprint: host.agentFingerprint, role: .control, timeout: 4)
                    let route = Route(kind: c.kind, address: c.label, ip: client.remoteIP ?? c.label, handshakeMs: client.handshakeMs)
                    collector.success(client, route)
                } catch {
                    collector.failure(error)
                }
            }
        }
        let (successes, lastError) = await collector.wait()
        guard !successes.isEmpty else { throw lastError }
        let chosen: (AgentClient, Route)
        switch preference {
        case .lanFirst:
            chosen = successes.first { $0.1.kind == .lan } ?? successes.min { $0.1.handshakeMs < $1.1.handshakeMs }!
        case .internetFirst:
            chosen = successes.first { $0.1.kind == .internet } ?? successes.min { $0.1.handshakeMs < $1.1.handshakeMs }!
        case .fastest:
            chosen = successes.min { $0.1.handshakeMs < $1.1.handshakeMs }!
        }
        for s in successes where s.0 !== chosen.0 { s.0.close() }
        return chosen
    }
}

/// Thread-safe accumulator for the parallel route probes.
private final class ProbeCollector {
    private let lock = NSLock()
    private let total: Int
    private let preferred: Route.Kind?
    private var finished = 0
    private var results: [(AgentClient, Route)] = []
    private var lastError: Error = AgentError(code: "unreachable", message: "The PC is not reachable.")
    private var cont: CheckedContinuation<([(AgentClient, Route)], Error), Never>?
    private var delivered = false
    private var graceArmed = false

    init(total: Int, preferred: Route.Kind?) {
        self.total = total
        self.preferred = preferred
    }

    func success(_ c: AgentClient, _ r: Route) {
        lock.lock()
        if delivered {
            lock.unlock()
            c.close()  // a slower route that lost the race
            return
        }
        results.append((c, r))
        finished += 1
        let done = (preferred != nil && r.kind == preferred) || finished == total
        lock.unlock()
        if done { deliver() } else { armGrace() }
    }

    func failure(_ e: Error) {
        lock.lock()
        finished += 1
        if let ae = e as? AgentError, ["pin", "auth", "localNetworkDenied"].contains(ae.code) { lastError = e }
        else if (lastError as? AgentError)?.code == "unreachable" { lastError = e }
        let done = finished == total
        lock.unlock()
        if done { deliver() }
    }

    /// After the first non-preferred success, wait up to 400 ms for a better route.
    private func armGrace() {
        lock.lock()
        let arm = !graceArmed
        graceArmed = true
        lock.unlock()
        if arm { DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { self.deliver() } }
    }

    private func deliver() {
        lock.lock()
        guard !delivered, let c = cont else {
            lock.unlock()
            return
        }
        delivered = true
        let out = (results, lastError)
        cont = nil
        lock.unlock()
        c.resume(returning: out)
    }

    func wait() async -> ([(AgentClient, Route)], Error) {
        await withCheckedContinuation { c in
            lock.lock()
            cont = c
            let ready = finished == total || (!results.isEmpty && results.contains { preferred != nil && $0.1.kind == preferred })
            lock.unlock()
            if ready { deliver() }
        }
    }
}
