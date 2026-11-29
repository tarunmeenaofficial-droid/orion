import CoreGraphics
import Network
import Security
import XCTest
@testable import Orion

final class CoordinateMapperTests: XCTestCase {
    // iPhone 16 Pro landscape (874 x 402 pt) showing a 1920x1080 desktop: pillarboxed, not stretched.
    let m = CoordinateMapper(viewSize: CGSize(width: 874, height: 402), videoSize: CGSize(width: 1920, height: 1080))

    func testAspectFitKeeps16by9() {
        let r = m.fitRect
        XCTAssertEqual(r.height, 402, accuracy: 0.01)
        XCTAssertEqual(r.width / r.height, 16.0 / 9.0, accuracy: 0.001)
        XCTAssertEqual(r.midX, 437, accuracy: 0.01)
    }

    func testCornersAndCenterMapExactly() {
        let r = m.fitRect
        XCTAssertEqual(m.normalized(CGPoint(x: r.minX, y: r.minY))!, CGPoint(x: 0, y: 0))
        let c = m.normalized(CGPoint(x: r.midX, y: r.midY))!
        XCTAssertEqual(c.x, 0.5, accuracy: 1e-6)
        XCTAssertEqual(c.y, 0.5, accuracy: 1e-6)
        let br = m.normalized(CGPoint(x: r.maxX - 0.001, y: r.maxY - 0.001))!
        XCTAssertEqual(br.x, 1, accuracy: 1e-4)
        XCTAssertEqual(br.y, 1, accuracy: 1e-4)
    }

    func testTouchesInBlackMarginsAreIgnored() {
        XCTAssertNil(m.normalized(CGPoint(x: 5, y: 200)))
        XCTAssertNil(m.normalized(CGPoint(x: 870, y: 200)))
    }

    func testPortraitPreviewWidth() {
        // Portrait: ~390 pt wide preview => ~219 pt tall (spec section 05).
        let p = CoordinateMapper(viewSize: CGSize(width: 390, height: 219.375), videoSize: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(p.fitRect.width, 390, accuracy: 0.01)
        XCTAssertEqual(p.fitRect.height, 219.375, accuracy: 0.01)
    }

    func testZoomKeepsAnchorAndClamps() {
        var z = m
        let anchor = CGPoint(x: 437, y: 201)
        let before = z.normalized(anchor)!
        z.zoomBy(2, anchor: anchor)
        XCTAssertEqual(z.zoom, 2)
        let after = z.normalized(anchor)!
        XCTAssertEqual(before.x, after.x, accuracy: 1e-6)
        XCTAssertEqual(before.y, after.y, accuracy: 1e-6)
        z.panBy(CGPoint(x: 10_000, y: 10_000))
        XCTAssertLessThanOrEqual(z.contentRect.minX, z.fitRect.minX + 0.001)  // never shows gaps
        z.zoomBy(100, anchor: anchor)
        XCTAssertEqual(z.zoom, CoordinateMapper.maxZoom)
        z.zoomBy(0.001, anchor: anchor)
        XCTAssertEqual(z.zoom, 1)
        XCTAssertEqual(z.pan, .zero)
    }
}

final class ProtocolTests: XCTestCase {
    func testFrameEncoding() throws {
        let body = Data([1, 2, 3])
        let f = try XCTUnwrap(AgentClient.encode(["t": "ping", "id": 1], body: body))
        let frameLen = Int(f[0]) << 24 | Int(f[1]) << 16 | Int(f[2]) << 8 | Int(f[3])
        let headerLen = Int(f[4]) << 8 | Int(f[5])
        XCTAssertEqual(frameLen, f.count - 4)
        XCTAssertEqual(frameLen, 2 + headerLen + body.count)
        XCTAssertEqual(f.suffix(3), body)
    }

    func testSasMatchesAgent() {
        // Same vector is asserted in tests/agent_tests.cpp against the C++ agent.
        XCTAssertEqual(PairingModel.sas(agentFp: "aa", clientFp: "bb", nonce: "n"), "360526")
    }

    func testPairingQRParse() {
        let fp = String(repeating: "ab", count: 32)
        let inv = PairingModel.parse("orion://pair?v=1&n=HP%20Victus&id=abc&a=192.168.1.5,100.101.1.2&p=47900&fp=\(fp)&k=nonce123")
        XCTAssertEqual(inv?.name, "HP Victus")
        XCTAssertEqual(inv?.addresses, ["192.168.1.5", "100.101.1.2"])
        XCTAssertEqual(inv?.fingerprint, fp)
        XCTAssertNil(PairingModel.parse("https://evil.example/pair?v=1"))
        XCTAssertNil(PairingModel.parse("orion://pair?v=1&a=1.2.3.4&fp=short&k=x"))
    }

    func testAnnexBToAVCC() {
        let annexB = Data([0, 0, 0, 1, 0x65, 0xAA, 0, 0, 1, 0x41, 0xBB, 0xCC])
        let avcc = VideoRenderer.annexBToAVCC(annexB)
        XCTAssertEqual(avcc, Data([0, 0, 0, 2, 0x65, 0xAA, 0, 0, 0, 3, 0x41, 0xBB, 0xCC]))
        XCTAssertEqual(VideoRenderer.stripStartCode(Data([0, 0, 1, 0x67, 1])), Data([0x67, 1]))
    }

    func testTailscaleDetection() {
        XCTAssertTrue(SavedHost.isTailscale("100.101.5.6"))
        XCTAssertFalse(SavedHost.isTailscale("100.200.5.6"))
        XCTAssertFalse(SavedHost.isTailscale("192.168.1.2"))
    }
}

final class InputTests: XCTestCase {
    func testModifierStateArmLockRelease() {
        let s = ModifierState()
        s.tap(.ctrl)
        XCTAssertEqual(s.active, .ctrl)
        s.consume()
        XCTAssertEqual(s.active, [])
        s.tap(.alt); s.tap(.alt)  // double tap locks
        XCTAssertTrue(s.locked.contains(.alt))
        s.consume()
        XCTAssertTrue(s.active.contains(.alt))
        s.tap(.alt)
        XCTAssertEqual(s.active, [])
    }

    func testVirtualKeys() {
        XCTAssertEqual(VK.letter("c"), 0x43)
        XCTAssertEqual(VK.f(12), 0x7B)
        XCTAssertNil(VK.letter("/"))
    }
}

final class IdentityTests: XCTestCase {
    func testSecureStoreRoundTrip() throws {
        let k = "test.\(UUID().uuidString)"
        try SecureStore.set(Data([1, 2, 3]), for: k)
        XCTAssertEqual(SecureStore.get(k), Data([1, 2, 3]))
        try SecureStore.set(Data([4]), for: k)  // overwrite in place
        XCTAssertEqual(SecureStore.get(k), Data([4]))
        SecureStore.delete(k)
        XCTAssertNil(SecureStore.get(k))
        // Visible in CI logs: which storage path this build actually uses.
        print("Keychain probe status:", Keychain.set(Data([1]), for: "test.probe"))
        Keychain.delete("test.probe")
    }

    func testClientIdentityIsUsable() throws {
        let id = try ClientIdentity.shared()
        XCTAssertEqual(id.fingerprint.count, 64)
        XCTAssertEqual(id.uniqueId.count, 16)
        var cert: SecCertificate?
        XCTAssertEqual(SecIdentityCopyCertificate(id.secIdentity, &cert), errSecSuccess)
        XCTAssertEqual(cert.map { SecCertificateCopyData($0) as Data }, id.certDER)
        var key: SecKey?
        XCTAssertEqual(SecIdentityCopyPrivateKey(id.secIdentity, &key), errSecSuccess)
        let privateKey = try XCTUnwrap(key)
        let msg = Data("orion".utf8)
        var err: Unmanaged<CFError>?
        let sig = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, msg as CFData, &err) as Data?
        XCTAssertNotNil(sig)
        XCTAssertEqual(sig, id.sign(msg))  // PKCS#1 v1.5 is deterministic: iOS and mbedtls must agree
        XCTAssertNoThrow(try ClientIdentity.makeSecIdentity(cert: id.certDER, key: id.keyDER))
        XCTAssertTrue(try ClientIdentity.shared() === id)
    }

    /// The identity must work for mutual TLS (what the Orion Agent requires), not just exist.
    func testMutualTLSLoopback() throws {
        let id = try ClientIdentity.shared()
        let q = DispatchQueue(label: "test.tls")
        let serverTLS = NWProtocolTLS.Options()
        let so = serverTLS.securityProtocolOptions
        sec_protocol_options_set_local_identity(so, try XCTUnwrap(sec_identity_create(id.secIdentity)))
        sec_protocol_options_set_peer_authentication_required(so, true)
        let sawClientCert = expectation(description: "server received the client certificate")
        sawClientCert.assertForOverFulfill = false
        sec_protocol_options_set_verify_block(so, { _, trust, complete in
            let t = sec_trust_copy_ref(trust).takeRetainedValue()
            if let chain = SecTrustCopyCertificateChain(t) as? [SecCertificate], let leaf = chain.first,
               SecCertificateCopyData(leaf) as Data == id.certDER {
                sawClientCert.fulfill()
            }
            complete(true)
        }, q)
        let listener = try NWListener(using: NWParameters(tls: serverTLS), on: .any)
        listener.newConnectionHandler = { c in
            c.start(queue: q)
            c.receive(minimumIncompleteLength: 1, maximumLength: 16) { _, _, _, _ in }
        }
        let listening = expectation(description: "listener ready")
        listening.assertForOverFulfill = false
        listener.stateUpdateHandler = { state in if case .ready = state { listening.fulfill() } }
        listener.start(queue: q)
        wait(for: [listening], timeout: 5)
        let port = try XCTUnwrap(listener.port)

        let clientTLS = NWProtocolTLS.Options()
        let co = clientTLS.securityProtocolOptions
        sec_protocol_options_set_local_identity(co, try XCTUnwrap(sec_identity_create(id.secIdentity)))
        sec_protocol_options_set_verify_block(co, { _, _, complete in complete(true) }, q)
        let conn = NWConnection(host: "127.0.0.1", port: port, using: NWParameters(tls: clientTLS))
        let connected = expectation(description: "client TLS ready")
        connected.assertForOverFulfill = false
        conn.stateUpdateHandler = { state in if case .ready = state { connected.fulfill() } }
        conn.start(queue: q)
        wait(for: [connected, sawClientCert], timeout: 10)
        conn.cancel()
        listener.cancel()
    }

    func testFriendlyPairingErrors() {
        XCTAssertTrue(PairingModel.friendly(AgentError(code: "auth", message: "device not paired")).contains("pairing window"))
        XCTAssertTrue(PairingModel.friendly(AgentError(code: "auth", message: "pairing code invalid or expired")).contains("expired"))
        XCTAssertTrue(IdentityError.storage(-34018).localizedDescription.contains("-34018"))
    }
}
