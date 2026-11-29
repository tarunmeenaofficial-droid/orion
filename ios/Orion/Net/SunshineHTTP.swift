import Foundation
import Security

struct SunshineError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Parsed GameStream XML response: root attributes + flat list of (tag, text).
struct NvResponse {
    var status = 0
    var statusMessage = ""
    var fields: [(String, String)] = []
    subscript(_ tag: String) -> String? { fields.first { $0.0 == tag }?.1 }
}

private final class NvParser: NSObject, XMLParserDelegate {
    var r = NvResponse()
    private var text = ""
    func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        if e == "root" {
            r.status = Int(a["status_code"] ?? "") ?? 0
            r.statusMessage = a["status_message"] ?? ""
        }
        text = ""
    }
    func parser(_ p: XMLParser, foundCharacters s: String) { text += s }
    func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
        r.fields.append((e, text.trimmingCharacters(in: .whitespacesAndNewlines)))
        text = ""
    }
}

/// HTTP(S) client for Sunshine's GameStream endpoints (pairing, app list, launch).
/// HTTPS uses the paired client certificate and pins Sunshine's certificate.
final class SunshineHTTP: NSObject, URLSessionDelegate {
    let host: String
    let httpPort: Int
    let httpsPort: Int
    var pinnedCert: Data?
    private let identity: ClientIdentity
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    init(host: String, httpPort: Int, httpsPort: Int, pinnedCert: Data?, identity: ClientIdentity) {
        self.host = host
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.pinnedCert = pinnedCert
        self.identity = identity
    }

    func invalidate() { session.invalidateAndCancel() }

    func request(_ path: String, _ query: [(String, String)] = [], https: Bool, timeout: TimeInterval = 10,
                 rawQuerySuffix: String = "") async throws -> NvResponse {
        let hostPart = host.contains(":") ? "[\(host)]" : host
        var q = [("uniqueid", identity.uniqueId), ("uuid", UUID().uuidString.lowercased())] + query
        if path == "/serverinfo" && !https { q.removeAll { $0.0 == "uniqueid" } }
        let qs = q.map { "\($0.0)=\($0.1.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0.1)" }.joined(separator: "&")
        let urlStr = "\(https ? "https" : "http")://\(hostPart):\(https ? httpsPort : httpPort)\(path)?\(qs)\(rawQuerySuffix)"
        guard let url = URL(string: urlStr) else { throw SunshineError(message: "Invalid host address.") }
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw SunshineError(message: "No response from Sunshine.") }
        let p = NvParser()
        let parser = XMLParser(data: data)
        parser.delegate = p
        guard parser.parse() else {
            throw SunshineError(message: "Unexpected response from Sunshine (HTTP \(http.statusCode)).")
        }
        if p.r.status != 200 {
            throw SunshineError(message: p.r.statusMessage.isEmpty ? "Sunshine error \(p.r.status)." : p.r.statusMessage)
        }
        return p.r
    }

    // MARK: URLSessionDelegate

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = space.serverTrust,
                  let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
                  let pinned = pinnedCert, SecCertificateCopyData(leaf) as Data == pinned else {
                completionHandler(.cancelAuthenticationChallenge, nil)  // only the pinned Sunshine certificate is accepted
                return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate:
            completionHandler(.useCredential, URLCredential(identity: identity.secIdentity, certificates: nil, persistence: .forSession))
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
