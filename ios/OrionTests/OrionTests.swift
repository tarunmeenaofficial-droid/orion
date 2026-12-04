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

final class AdaptiveQualityTests: XCTestCase {
    let base = QualityStep(width: 1920, height: 1080, fps: 120, bitrateKbps: 25_000)
    let clean = LinkSample(rttMs: 4, framesShown: 120)
    let busy = LinkSample(rttMs: 4, framesShown: 100, lostFrames: 5)

    func testLadderGoesDownBitrateThenFpsThenResolution() {
        let l = AdaptiveQuality.makeLadder(base: base)
        XCTAssertEqual(l.first, base)
        for (a, b) in zip(l, l.dropFirst()) {
            XCTAssertTrue(b.bitrateKbps < a.bitrateKbps || b.fps < a.fps || b.height < a.height, "every rung must be lower")
            XCTAssertLessThanOrEqual(b.bitrateKbps, a.bitrateKbps)
        }
        XCTAssertEqual(l[1].fps, 120)                 // first: only bitrate drops
        XCTAssertTrue(l.contains { $0.height == 1080 && $0.fps == 60 })
        XCTAssertEqual(l.last?.height, 720)
        XCTAssertGreaterThanOrEqual(l.last!.bitrateKbps, 3_000)
    }

    func testCleanLinkNeverChanges() {
        var a = AdaptiveQuality(base: base)
        for t in 0..<600 { XCTAssertNil(a.observe(clean, now: Double(t))) }
        XCTAssertEqual(a.level, 0)
    }

    func testSustainedLossStepsDownOnceThenWaits() {
        var a = AdaptiveQuality(base: base)
        var changes: [Int] = []
        for t in 0..<6 { if a.observe(busy, now: Double(t)) != nil { changes.append(t) } }
        XCTAssertEqual(changes, [2])  // 3rd bad second
        XCTAssertEqual(a.level, 1)
        // Still bad: the next step needs the minimum gap between relaunches (8 s).
        for t in 6..<10 { XCTAssertNil(a.observe(busy, now: Double(t))) }
        XCTAssertNotNil(a.observe(busy, now: 10))
        XCTAssertEqual(a.level, 2)
    }

    func testSingleBlipIsIgnored() {
        var a = AdaptiveQuality(base: base)
        XCTAssertNil(a.observe(busy, now: 0))
        for t in 1..<60 { XCTAssertNil(a.observe(clean, now: Double(t))) }
        XCTAssertEqual(a.level, 0)
    }

    func testOnAndOffTroubleStillStepsDown() {
        var a = AdaptiveQuality(base: base)
        var stepped = false
        for t in 0..<20 where !stepped { stepped = a.observe(t % 2 == 0 ? busy : clean, now: Double(t)) != nil }
        XCTAssertTrue(stepped)
    }

    func testRecoversAfterCleanPeriodAndBacksOffWhenFlapping() {
        var a = AdaptiveQuality(base: base)
        var t = 0.0
        var down = 0.0
        while a.level == 0 { if a.observe(busy, now: t) != nil { down = t }; t += 1 }
        var upAt: Double?
        while upAt == nil && t < down + 100 { if a.observe(clean, now: t) != nil { upAt = t }; t += 1 }
        XCTAssertNotNil(upAt)
        XCTAssertEqual(a.level, 0)
        XCTAssertGreaterThanOrEqual(upAt! - down, Double(AdaptiveQuality.baseUpgradeWait))
        // Trouble again right after going up: down again, and the next climb waits longer.
        var down2 = 0.0
        while a.level == 0 { if a.observe(busy, now: t) != nil { down2 = t }; t += 1 }
        var up2: Double?
        while up2 == nil && t < down2 + 400 { if a.observe(clean, now: t) != nil { up2 = t }; t += 1 }
        XCTAssertNotNil(up2)
        XCTAssertGreaterThan(up2! - down2, upAt! - down)
    }

    func testRisingLatencyCountsAsBusy() {
        var a = AdaptiveQuality(base: base)
        for t in 0..<10 { _ = a.observe(LinkSample(rttMs: 5, framesShown: 120), now: Double(t)) }
        XCTAssertTrue(a.isBad(LinkSample(rttMs: 60, framesShown: 120)))
        XCTAssertFalse(a.isBad(LinkSample(rttMs: 12, framesShown: 120)))
    }

    func testIdleDesktopIsNotBad() {
        let a = AdaptiveQuality(base: base)
        XCTAssertFalse(a.isBad(LinkSample(rttMs: 4, framesShown: 0)))  // static screen sends no frames
    }
}

final class TransferTests: XCTestCase {
    func testOnlyPrivateAddressesAreUsedForWiFi() {
        XCTAssertTrue(TransferManager.isPrivateIPv4("192.168.1.20"))
        XCTAssertTrue(TransferManager.isPrivateIPv4("192.168.137.1"))   // the PC's own hotspot
        XCTAssertTrue(TransferManager.isPrivateIPv4("10.0.0.7"))
        XCTAssertTrue(TransferManager.isPrivateIPv4("172.20.3.4"))
        XCTAssertFalse(TransferManager.isPrivateIPv4("172.32.0.1"))
        XCTAssertFalse(TransferManager.isPrivateIPv4("100.101.102.103"))  // Tailscale: internet route
        XCTAssertFalse(TransferManager.isPrivateIPv4("8.8.8.8"))
        XCTAssertFalse(TransferManager.isPrivateIPv4("fe80::1"))
        XCTAssertFalse(TransferManager.isPrivateIPv4("192.168.1"))
    }

    func testMissingBlockRangesAndSizes() {
        XCTAssertEqual(TransferManager.blocks([[0, 2], [5, 5]]), [0, 1, 2, 5])
        XCTAssertEqual(TransferManager.blocks(nil), [])
        // 10 MB file in 4 MB blocks: 4 + 4 + 2.
        let size: Int64 = 10 << 20
        XCTAssertEqual(TransferManager.bytes(of: [0, 1, 2], block: 4 << 20, size: size), size)
        XCTAssertEqual(TransferManager.bytes(of: [2], block: 4 << 20, size: size), 2 << 20)
    }

    func testSavedQueueRoundTrip() throws {
        let s = TransferManager.SavedItem(tid: "tid-1", name: "IMG_0001.MOV", size: 123_456_789, dest: "iphone-videos",
                                          assetId: "A/L0/001", resName: "IMG_0001.MOV", resType: 2, created: 1, modified: 2,
                                          state: "done", verified: false, pendingVerify: true, alreadyOnPC: false,
                                          sha256: String(repeating: "a", count: 64), savedName: "IMG_0001 (1).MOV",
                                          savedFolder: "iPhone Videos", failure: nil)
        let back = try JSONDecoder().decode([TransferManager.SavedItem].self, from: JSONEncoder().encode([s]))
        XCTAssertEqual(back.first?.savedName, "IMG_0001 (1).MOV")
        XCTAssertEqual(back.first?.pendingVerify, true)
        XCTAssertEqual(back.first?.size, 123_456_789)
    }
}
