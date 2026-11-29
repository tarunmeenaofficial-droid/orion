import Foundation
import Security

/// Low-level Keychain access. Items are device-only and available after first unlock so
/// auto-connect works when the app is reopened, but never sync to iCloud or other devices.
/// Every call returns the real OSStatus so failures can be reported instead of guessed.
enum Keychain {
    private static let service = "app.orion.remote"

    private static func base(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key]
    }

    /// Adds the item, or updates it in place if it already exists.
    @discardableResult
    static func set(_ data: Data, for key: String) -> OSStatus {
        var add = base(key)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        var status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
            status = SecItemUpdate(base(key) as CFDictionary, update as CFDictionary)
            if status != errSecSuccess {
                // An old item with incompatible attributes: replace it.
                SecItemDelete(base(key) as CFDictionary)
                status = SecItemAdd(add as CFDictionary, nil)
            }
        }
        return status
    }

    static func get(_ key: String) -> (data: Data?, status: OSStatus) {
        var q = base(key)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        return (status == errSecSuccess ? out as? Data : nil, status)
    }

    static func delete(_ key: String) {
        SecItemDelete(base(key) as CFDictionary)
    }

    static func describe(_ status: OSStatus) -> String {
        switch status {
        case errSecMissingEntitlement: return "app signing is missing Keychain access"
        case errSecInteractionNotAllowed: return "iPhone is locked"
        case errSecDuplicateItem: return "duplicate item"
        case errSecNotAvailable: return "Keychain not available"
        default: return (SecCopyErrorMessageString(status, nil) as String?) ?? "unknown"
        }
    }
}

/// Where Orion keeps secrets (its key pair, paired PCs). Uses the Keychain; if the Keychain refuses
/// (e.g. a sideloaded build signed without Keychain entitlements, error -34018), it falls back to a
/// file protected by iOS Data Protection (encrypted until first unlock, excluded from backups) so
/// pairing never dead-ends.
enum SecureStore {
    struct Failure: Error, LocalizedError {
        let status: OSStatus
        var errorDescription: String? { "Secure storage failed (error \(status): \(Keychain.describe(status)))." }
    }

    private static let lock = NSLock()

    private static var folder: URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        var dir = base.appendingPathComponent("Orion/Secure", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                     attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? dir.setResourceValues(rv)
        }
        return dir
    }

    private static func fileURL(_ key: String) -> URL? {
        let safe = String(key.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
        return folder?.appendingPathComponent(safe + ".bin")
    }

    /// Saves `data`. Throws only if both the Keychain and the protected file fail.
    static func set(_ data: Data, for key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let status = Keychain.set(data, for: key)
        if status == errSecSuccess {
            if let url = fileURL(key) { try? FileManager.default.removeItem(at: url) }
            return
        }
        Log.warn("Keychain save '\(key)' failed (\(status): \(Keychain.describe(status))); using protected file")
        guard let url = fileURL(key) else { throw Failure(status: status) }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            Log.error("protected file save '\(key)' failed: \(error.localizedDescription)")
            throw Failure(status: status)
        }
    }

    static func get(_ key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let r = Keychain.get(key)
        if let d = r.data { return d }
        if r.status != errSecItemNotFound { Log.warn("Keychain read '\(key)' failed (\(r.status))") }
        guard let url = fileURL(key) else { return nil }
        return try? Data(contentsOf: url)
    }

    static func delete(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        Keychain.delete(key)
        if let url = fileURL(key) { try? FileManager.default.removeItem(at: url) }
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    var hexUpper: String { map { String(format: "%02X", $0) }.joined() }

    init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        func v(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        while i < chars.count {
            guard let h = v(chars[i]), let l = v(chars[i + 1]) else { return nil }
            out.append(h << 4 | l)
            i += 2
        }
        self = out
    }

    static func random(_ n: Int) -> Data {
        var d = Data(count: n)
        let ok = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
        precondition(ok == errSecSuccess, "secure random unavailable")
        return d
    }
}
