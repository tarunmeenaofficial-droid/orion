import Foundation

/// A trusted PC. Identity is the pinned agent certificate fingerprint (and Sunshine's pinned
/// certificate) - never the IP address, which can change.
struct SavedHost: Codable, Identifiable, Equatable {
    var id: String                 // agent host ID
    var name: String
    var agentFingerprint: String   // SHA-256 hex of the agent TLS certificate
    var agentPort: Int = 47900
    var addresses: [String] = []   // last known LAN + Tailscale addresses
    var tailscaleName: String?     // optional MagicDNS name, e.g. "victus" or "victus.tailnet.ts.net"
    var sunshineCertDER: Data?     // pinned after Moonlight pairing
    var sunshineHttpsPort: Int = 47984
    var sunshineHttpPort: Int = 47989
    var lastConnected: Date?
    var lastRoute: String?         // "lan" | "internet"

    /// 100.64.0.0/10 is the CGNAT range Tailscale uses for device addresses.
    static func isTailscale(_ addr: String) -> Bool {
        let parts = addr.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 && parts[0] == 100 && (64...127).contains(parts[1])
    }
    var lanAddresses: [String] { addresses.filter { !SavedHost.isTailscale($0) } }
    var internetAddresses: [String] {
        var a = addresses.filter { SavedHost.isTailscale($0) }
        if let t = tailscaleName, !t.isEmpty { a.append(t) }
        return a
    }
}

enum HostStore {
    private static let key = "hosts.v1"

    static func all() -> [SavedHost] {
        guard let d = SecureStore.get(key), let hosts = try? JSONDecoder().decode([SavedHost].self, from: d) else { return [] }
        return hosts
    }

    static func save(_ host: SavedHost) {
        var hosts = all().filter { $0.id != host.id }
        hosts.insert(host, at: 0)
        write(hosts)
    }

    static func remove(id: String) {
        write(all().filter { $0.id != id })
    }

    private static func write(_ hosts: [SavedHost]) {
        do {
            try SecureStore.set(try JSONEncoder().encode(hosts), for: key)
        } catch {
            Log.error("could not save paired PCs: \(error.localizedDescription)")
        }
    }

    static var primary: SavedHost? { all().first }
}
