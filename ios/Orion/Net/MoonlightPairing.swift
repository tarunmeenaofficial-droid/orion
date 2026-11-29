import CryptoKit
import Foundation

/// Standard GameStream pairing handshake against Sunshine (same steps as Moonlight clients),
/// using the PIN the Orion Agent submitted to Sunshine on our behalf.
/// The cryptographic steps are covered off-device by tests/ios_native_tests.c.
enum MoonlightPairing {
    struct Result {
        let serverCertDER: Data
    }

    static func pemFromDER(_ der: Data) -> String {
        let b64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN CERTIFICATE-----\n\(b64)\n-----END CERTIFICATE-----\n"
    }

    private static func aes(_ key: Data, _ data: Data, encrypt: Bool) throws -> Data {
        var out = [UInt8](repeating: 0, count: data.count)
        let rc = key.withUnsafeBytes { k in
            data.withUnsafeBytes { d in
                oc_aes128_ecb(k.bindMemory(to: UInt8.self).baseAddress, encrypt ? 1 : 0,
                              d.bindMemory(to: UInt8.self).baseAddress, data.count, &out)
            }
        }
        guard rc == 0 else { throw SunshineError(message: "Pairing encryption failed.") }
        return Data(out)
    }

    private static func certSignature(_ der: Data) throws -> Data {
        var sig = [UInt8](repeating: 0, count: 1024)
        var len = 0
        let rc = der.withUnsafeBytes { oc_cert_signature($0.bindMemory(to: UInt8.self).baseAddress, der.count, &sig, sig.count, &len) }
        guard rc == 0 else { throw SunshineError(message: "Invalid certificate.") }
        return Data(sig[0..<len])
    }

    private static func verify(certDER: Data, data: Data, signature: Data) -> Bool {
        certDER.withUnsafeBytes { c in
            data.withUnsafeBytes { d in
                signature.withUnsafeBytes { s in
                    oc_verify_sha256(c.bindMemory(to: UInt8.self).baseAddress, certDER.count,
                                     d.bindMemory(to: UInt8.self).baseAddress, data.count,
                                     s.bindMemory(to: UInt8.self).baseAddress, signature.count) == 0
                }
            }
        }
    }

    static func pair(http: SunshineHTTP, pin: String, deviceName: String, identity: ClientIdentity) async throws -> Result {
        let salt = Data.random(16)
        let aesKey = Data(SHA256.hash(data: salt + Data(pin.utf8))).prefix(16)
        let clientPem = Data(pemFromDER(identity.certDER).utf8)
        let name = deviceName

        // 1. getservercert - blocks until the PIN is entered on the host (the agent does it).
        let r1 = try await http.request("/pair", [("devicename", name), ("updateState", "1"), ("phrase", "getservercert"),
                                                  ("salt", salt.hex), ("clientcert", clientPem.hex)], https: false, timeout: 95)
        guard r1["paired"] == "1", let plain = r1["plaincert"], let pemBytes = Data(hex: plain) else {
            throw SunshineError(message: "Sunshine did not accept the pairing request (another pairing in progress?).")
        }
        var der = [UInt8](repeating: 0, count: 8192)
        var derLen = 0
        let pemRc = pemBytes.withUnsafeBytes { p in
            oc_pem_to_der(p.bindMemory(to: CChar.self).baseAddress, pemBytes.count, &der, der.count, &derLen)
        }
        guard pemRc == 0 else { throw SunshineError(message: "Sunshine sent an invalid certificate.") }
        let serverCert = Data(der[0..<derLen])
        http.pinnedCert = serverCert

        do {
            // 2. client challenge
            let clientChallenge = Data.random(16)
            let r2 = try await http.request("/pair", [("devicename", name), ("updateState", "1"),
                                                      ("clientchallenge", try aes(aesKey, clientChallenge, encrypt: true).hex)], https: false)
            guard r2["paired"] == "1", let enc = r2["challengeresponse"].flatMap({ Data(hex: $0) }), enc.count == 48 else {
                throw SunshineError(message: "Pairing step 2 failed.")
            }
            let dec = try aes(aesKey, enc, encrypt: false)
            let serverResponse = dec.prefix(32)
            let serverChallenge = dec.subdata(in: 32..<48)

            // 3. answer the server challenge
            let clientSecret = Data.random(16)
            let hashIn = serverChallenge + (try certSignature(identity.certDER)) + clientSecret
            let answer = try aes(aesKey, Data(SHA256.hash(data: hashIn)), encrypt: true)
            let r3 = try await http.request("/pair", [("devicename", name), ("updateState", "1"),
                                                      ("serverchallengeresp", answer.hex)], https: false)
            guard r3["paired"] == "1", let secretResp = r3["pairingsecret"].flatMap({ Data(hex: $0) }), secretResp.count > 16 else {
                throw SunshineError(message: "Pairing step 3 failed.")
            }
            let serverSecret = secretResp.prefix(16)
            let serverSig = secretResp.subdata(in: 16..<secretResp.count)
            guard verify(certDER: serverCert, data: Data(serverSecret), signature: serverSig) else {
                throw SunshineError(message: "Sunshine's certificate signature is invalid (possible interception).")
            }
            let expected = Data(SHA256.hash(data: clientChallenge + (try certSignature(serverCert)) + serverSecret))
            guard expected == serverResponse else { throw SunshineError(message: "Incorrect PIN.") }

            // 4. prove we own the client key
            guard let sig = identity.sign(clientSecret) else { throw SunshineError(message: "Signing failed.") }
            let r4 = try await http.request("/pair", [("devicename", name), ("updateState", "1"),
                                                      ("clientpairingsecret", (clientSecret + sig).hex)], https: false)
            guard r4["paired"] == "1" else { throw SunshineError(message: "Pairing step 4 failed.") }

            // 5. confirm over HTTPS with both certificates
            let r5 = try await http.request("/pair", [("devicename", name), ("updateState", "1"), ("phrase", "pairchallenge")], https: true)
            guard r5["paired"] == "1" else { throw SunshineError(message: "Pairing step 5 failed.") }
        } catch {
            _ = try? await http.request("/unpair", [], https: false)
            throw error
        }
        return Result(serverCertDER: serverCert)
    }
}
