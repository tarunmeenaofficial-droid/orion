import CryptoKit
import Darwin
import Foundation
import Security

enum IdentityError: Error, LocalizedError {
    case generation
    case storage(OSStatus)
    case identity(OSStatus, String)

    var errorDescription: String? {
        switch self {
        case .generation:
            return "Could not create this iPhone's security key. Tap Try again."
        case .storage(let s):
            return "Could not save this iPhone's security key (error \(s): \(Keychain.describe(s))). "
                + "Restart the iPhone and try again; if it repeats, reinstall Orion with Sideloadly."
        case .identity(let s, let step):
            return "Could not prepare this iPhone's security identity (\(step), error \(s)). Tap Try again."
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
    private static let certLabel = "Orion client"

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
        let uid = loadOrCreateUniqueId()

        // 1. Reuse the saved key pair if it is intact (keeps existing pairings valid).
        if let cert = SecureStore.get(certKey), let key = SecureStore.get(keyKey) {
            do {
                let id = try makeSecIdentity(cert: cert, key: key)
                return ClientIdentity(cert: cert, key: key, identity: id, uniqueId: uid)
            } catch {
                Log.warn("saved identity unusable (\(error.localizedDescription)); generating a new one")
            }
        }

        // 2. Generate a fresh one. Pairing is the only time this happens, so old pairings are not lost.
        var c = [UInt8](repeating: 0, count: 4096), k = [UInt8](repeating: 0, count: 4096)
        var cl = 0, kl = 0
        guard oc_generate_identity(&c, c.count, &cl, &k, k.count, &kl) == 0, cl > 0, kl > 0 else { throw IdentityError.generation }
        let cert = Data(c[0..<cl])
        let key = Data(k[0..<kl])
        for i in k.indices { k[i] = 0 }  // wipe the private key copy
        let id = try makeSecIdentity(cert: cert, key: key)  // validate before saving
        removeKeychainIdentityItems()
        do {
            try SecureStore.set(cert, for: certKey)
            try SecureStore.set(key, for: keyKey)
        } catch let f as SecureStore.Failure {
            SecureStore.delete(certKey)
            SecureStore.delete(keyKey)
            throw IdentityError.storage(f.status)
        }
        Log.info("generated new client identity")
        return ClientIdentity(cert: cert, key: key, identity: id, uniqueId: uid)
    }

    private static func loadOrCreateUniqueId() -> String {
        if let u = SecureStore.get(uidKey), let s = String(data: u, encoding: .utf8), s.count == 16 { return s }
        let uid = Data.random(8).hexUpper
        try? SecureStore.set(Data(uid.utf8), for: uidKey)
        return uid
    }

    // MARK: - SecIdentity

    private typealias SecIdentityCreateFn = @convention(c) (CFAllocator?, SecCertificate, SecKey) -> Unmanaged<SecIdentity>?

    /// Security.framework's SecIdentityCreate builds an identity from an in-memory certificate + key,
    /// with no Keychain involved (looked up at runtime; nil if ever unavailable).
    private static let secIdentityCreate: SecIdentityCreateFn? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SecIdentityCreate") else { return nil }  // RTLD_DEFAULT
        return unsafeBitCast(sym, to: SecIdentityCreateFn.self)
    }()

    /// Turns the DER key + certificate into a SecIdentity usable for TLS client authentication.
    /// Prefers an in-memory identity (works even when the Keychain is unavailable); falls back to the
    /// classic Keychain import.
    static func makeSecIdentity(cert: Data, key: Data) throws -> SecIdentity {
        guard let secCert = SecCertificateCreateWithData(nil, cert as CFData) else {
            throw IdentityError.identity(errSecDecode, "certificate")
        }
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                    kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
                                    kSecAttrKeySizeInBits as String: 2048]
        var err: Unmanaged<CFError>?
        guard let secKey = SecKeyCreateWithData(key as CFData, attrs as CFDictionary, &err) else {
            let code = err.map { OSStatus(truncatingIfNeeded: CFErrorGetCode($0.takeRetainedValue())) } ?? errSecDecode
            throw IdentityError.identity(code, "private key")
        }
        if let create = secIdentityCreate, let id = create(kCFAllocatorDefault, secCert, secKey)?.takeRetainedValue() {
            return id
        }
        Log.warn("in-memory identity unavailable; using Keychain import")
        return try keychainIdentity(cert: cert, secCert: secCert, secKey: secKey)
    }

    private static func keychainIdentity(cert: Data, secCert: SecCertificate, secKey: SecKey) throws -> SecIdentity {
        if let id = findKeychainIdentity(matching: cert) { return id }
        let addKey: [String: Any] = [kSecClass as String: kSecClassKey,
                                     kSecValueRef as String: secKey,
                                     kSecAttrApplicationTag as String: tag,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let s1 = SecItemAdd(addKey as CFDictionary, nil)
        guard s1 == errSecSuccess || s1 == errSecDuplicateItem else { throw IdentityError.identity(s1, "key import") }
        let addCert: [String: Any] = [kSecClass as String: kSecClassCertificate,
                                      kSecValueRef as String: secCert,
                                      kSecAttrLabel as String: certLabel,
                                      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let s2 = SecItemAdd(addCert as CFDictionary, nil)
        guard s2 == errSecSuccess || s2 == errSecDuplicateItem else { throw IdentityError.identity(s2, "certificate import") }
        guard let id = findKeychainIdentity(matching: cert) else { throw IdentityError.identity(errSecItemNotFound, "identity lookup") }
        return id
    }

    private static func findKeychainIdentity(matching cert: Data) -> SecIdentity? {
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

    private static func removeKeychainIdentityItems() {
        SecItemDelete([kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag] as CFDictionary)
        SecItemDelete([kSecClass as String: kSecClassCertificate, kSecAttrLabel as String: certLabel] as CFDictionary)
    }

    // MARK: - Use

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
        SecureStore.delete(certKey)
        SecureStore.delete(keyKey)
        removeKeychainIdentityItems()
        cached = nil
    }
}
