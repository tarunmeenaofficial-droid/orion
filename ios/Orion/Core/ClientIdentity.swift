import CryptoKit
import Foundation
import Security

enum IdentityError: Error, LocalizedError {
    case generation, keyImport, identityLookup
    var errorDescription: String? {
        switch self {
        case .generation: return "Could not create this iPhone's security key."
        case .keyImport: return "Could not store the security key in the Keychain."
        case .identityLookup: return "Could not load the security identity from the Keychain."
        }
    }
}

/// This iPhone's single client identity: an RSA-2048 key and self-signed certificate.
/// It is presented to Sunshine (Moonlight pairing) and to the Orion Agent (mutual TLS), so one
/// pairing authorizes both, and one revoke removes both.
final class ClientIdentity {
    let certDER: Data
    let keyDER: Data
    let secIdentity: SecIdentity
    /// SHA-256 of the certificate (what the agent stores in its trust store).
    let fingerprint: String
    /// Stable random ID sent as Moonlight `uniqueid`.
    let uniqueId: String

    private static let certKey = "identity.cert"
    private static let keyKey = "identity.key"
    private static let uidKey = "identity.uniqueid"
    private static let tag = "app.orion.remote.clientkey".data(using: .utf8)!

    private static var cached: ClientIdentity?
    private static let lock = NSLock()

    static func shared() throws -> ClientIdentity {
        lock.lock()
        defer { lock.unlock() }
        if let c = cached { return c }
        let c = try loadOrCreate()
        cached = c
        return c
    }

    private init(cert: Data, key: Data, identity: SecIdentity, uniqueId: String) {
        certDER = cert
        keyDER = key
        secIdentity = identity
        self.uniqueId = uniqueId
        fingerprint = SHA256.hash(data: cert).map { String(format: "%02x", $0) }.joined()
    }

    private static func loadOrCreate() throws -> ClientIdentity {
        var cert = Keychain.get(certKey)
        var key = Keychain.get(keyKey)
        if cert == nil || key == nil {
            var c = [UInt8](repeating: 0, count: 4096), k = [UInt8](repeating: 0, count: 4096)
            var cl = 0, kl = 0
            guard oc_generate_identity(&c, c.count, &cl, &k, k.count, &kl) == 0 else { throw IdentityError.generation }
            cert = Data(c[0..<cl])
            key = Data(k[0..<kl])
            for i in k.indices { k[i] = 0 }  // wipe the private key copy
            guard Keychain.set(cert!, for: certKey), Keychain.set(key!, for: keyKey) else { throw IdentityError.keyImport }
            removeIdentityItems()
            Log.info("generated new client identity")
        }
        let uid: String
        if let u = Keychain.get(uidKey), let s = String(data: u, encoding: .utf8) {
            uid = s
        } else {
            uid = Data.random(8).hexUpper
            _ = Keychain.set(uid.data(using: .utf8)!, for: uidKey)
        }
        let identity = try makeSecIdentity(cert: cert!, key: key!)
        return ClientIdentity(cert: cert!, key: key!, identity: identity, uniqueId: uid)
    }

    /// Imports key + certificate so iOS can present them as a client certificate (TLS/URLSession).
    private static func makeSecIdentity(cert: Data, key: Data) throws -> SecIdentity {
        guard let secCert = SecCertificateCreateWithData(nil, cert as CFData) else { throw IdentityError.keyImport }
        if let id = findIdentity(matching: cert) { return id }
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                    kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
                                    kSecAttrKeySizeInBits as String: 2048]
        var err: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(key as CFData, attrs as CFDictionary, &err) else { throw IdentityError.keyImport }
        let addKey: [String: Any] = [kSecClass as String: kSecClassKey,
                                     kSecValueRef as String: secKey,
                                     kSecAttrApplicationTag as String: tag,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let s1 = SecItemAdd(addKey as CFDictionary, nil)
        guard s1 == errSecSuccess || s1 == errSecDuplicateItem else { throw IdentityError.keyImport }
        let addCert: [String: Any] = [kSecClass as String: kSecClassCertificate,
                                      kSecValueRef as String: secCert,
                                      kSecAttrLabel as String: "Orion client",
                                      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let s2 = SecItemAdd(addCert as CFDictionary, nil)
        guard s2 == errSecSuccess || s2 == errSecDuplicateItem else { throw IdentityError.keyImport }
        guard let id = findIdentity(matching: cert) else { throw IdentityError.identityLookup }
        return id
    }

    private static func findIdentity(matching cert: Data) -> SecIdentity? {
        let q: [String: Any] = [kSecClass as String: kSecClassIdentity,
                                kSecReturnRef as String: true,
                                kSecMatchLimit as String: kSecMatchLimitAll]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [SecIdentity] else { return nil }
        for id in items {
            var c: SecCertificate?
            if SecIdentityCopyCertificate(id, &c) == errSecSuccess, let c, SecCertificateCopyData(c) as Data == cert { return id }
        }
        return nil
    }

    private static func removeIdentityItems() {
        SecItemDelete([kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag] as CFDictionary)
        SecItemDelete([kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: "Orion client"] as CFDictionary)
    }

    /// RSA PKCS#1 v1.5 SHA-256 signature with the client key (Moonlight pairing stage 4).
    func sign(_ data: Data) -> Data? {
        var sig = [UInt8](repeating: 0, count: 512)
        var len = 0
        let rc = keyDER.withUnsafeBytes { k in
            data.withUnsafeBytes { d in
                oc_sign_sha256(k.bindMemory(to: UInt8.self).baseAddress, keyDER.count,
                               d.bindMemory(to: UInt8.self).baseAddress, data.count, &sig, sig.count, &len)
            }
        }
        return rc == 0 ? Data(sig[0..<len]) : nil
    }

    /// Deletes the identity (used by "Forget all devices"). A new one is made on next use.
    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        Keychain.delete(certKey)
        Keychain.delete(keyKey)
        removeIdentityItems()
        cached = nil
    }
}
