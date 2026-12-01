import Foundation

/// One rung of the quality ladder. Sunshine/moonlight can't change bitrate mid-stream, so moving
/// to another rung means a quick stream relaunch (about a second) - the controller below is
/// deliberately slow to change and quick to stay put.
struct QualityStep: Equatable {
    var width: Int
    var height: Int
    var fps: Int
    var bitrateKbps: Int

    var label: String { "\(height)p\(fps) · \(Self.mbps(bitrateKbps)) Mbps" }

    static func mbps(_ kbps: Int) -> String {
        let m = Double(kbps) / 1000
        return m >= 10 ? String(Int(m.rounded())) : String(format: "%.1f", m)
    }
}

/// One second of link measurements.
struct LinkSample {
    var rttMs: Double?          // moonlight's RTT estimate (control channel)
    var framesShown = 0         // frames decoded and displayed in this second
    var lostFrames = 0          // frame-number gaps (unrecoverable loss, incl. frames skipped waiting for a keyframe)
    var packetLossPct = 0.0     // video packets lost on Wi-Fi (repaired by FEC or not), percent
    var poorConnection = false  // moonlight's own CONN_STATUS_POOR
    var queueDrops = 0          // frames dropped because the decoder fell behind
}

/// Steps quality down when the link gets busy (loss or rising latency) and back up once it has
/// been clean for a while. Pure logic, unit-tested in OrionTests.
struct AdaptiveQuality {
    private(set) var ladder: [QualityStep]
    private(set) var level = 0
    var current: QualityStep { ladder[level] }

    // Tuning (seconds of 1 Hz samples).
    static let badToStepDown = 3        // ~3 s of trouble (or longer on-and-off) before lowering quality
    static let minSecondsBetweenChanges = 8.0
    static let baseUpgradeWait = 20     // clean seconds before trying one rung higher
    static let maxUpgradeWait = 160

    private var badScore = 0.0   // +1 per bad second, -0.5 per clean one (catches on-off trouble too)
    private var goodStreak = 0
    private var upgradeWait = AdaptiveQuality.baseUpgradeWait
    private var lastChange = -Double.infinity
    private var lastUpgrade = -Double.infinity
    private var rttHistory: [Double] = []

    init(base: QualityStep) {
        ladder = AdaptiveQuality.makeLadder(base: base)
    }

    /// base → 70 % bitrate → 50 % → (120 → 60 fps) → 720p → 720p at a low floor.
    static func makeLadder(base: QualityStep) -> [QualityStep] {
        let floorKbps = 3_000
        func kbps(_ f: Double) -> Int { max(floorKbps, Int(Double(base.bitrateKbps) * f)) }
        var steps = [base]
        steps.append(QualityStep(width: base.width, height: base.height, fps: base.fps, bitrateKbps: kbps(0.7)))
        steps.append(QualityStep(width: base.width, height: base.height, fps: base.fps, bitrateKbps: kbps(0.5)))
        let fps60 = min(base.fps, 60)
        if base.fps > 60 {
            steps.append(QualityStep(width: base.width, height: base.height, fps: fps60, bitrateKbps: kbps(0.4)))
        }
        if base.height > 720 {
            steps.append(QualityStep(width: 1280, height: 720, fps: fps60, bitrateKbps: kbps(0.3)))
        }
        steps.append(QualityStep(width: min(base.width, 1280), height: min(base.height, 720), fps: fps60, bitrateKbps: kbps(0.2)))
        // Drop rungs that aren't actually lower than the previous one.
        var out: [QualityStep] = []
        for s in steps {
            if let p = out.last, s.bitrateKbps >= p.bitrateKbps, s.height == p.height, s.fps == p.fps { continue }
            out.append(s)
        }
        return out
    }

    /// Lowest RTT of the last 30 s: what this link does when it isn't busy.
    var baselineRtt: Double? { rttHistory.min() }

    func isBad(_ s: LinkSample) -> Bool {
        if s.poorConnection || s.lostFrames >= 2 || s.queueDrops >= 3 || s.packetLossPct >= 5 { return true }
        let total = s.framesShown + s.lostFrames
        if total >= 10, Double(s.lostFrames) / Double(total) > 0.02 { return true }
        if let rtt = s.rttMs, let base = baselineRtt, rttHistory.count >= 5, rtt > base + 25, rtt > base * 2 { return true }
        return false
    }

    /// Feed one sample per second. Returns the new step when the stream should be relaunched.
    mutating func observe(_ s: LinkSample, now: TimeInterval) -> QualityStep? {
        let bad = isBad(s)
        if let rtt = s.rttMs, rtt > 0 {
            rttHistory.append(rtt)
            if rttHistory.count > 30 { rttHistory.removeFirst() }
        }
        if bad {
            badScore += 1
            goodStreak = 0
            guard badScore >= Double(Self.badToStepDown), level < ladder.count - 1,
                  now - lastChange >= Self.minSecondsBetweenChanges else { return nil }
            // Went down again soon after going up: this link can't hold the higher rung, so wait
            // twice as long before the next attempt (no see-sawing every 20 s).
            if now - lastUpgrade < 30 { upgradeWait = min(upgradeWait * 2, Self.maxUpgradeWait) }
            level += 1
            badScore = 0
            lastChange = now
            return current
        }
        badScore = max(0, badScore - 0.5)
        goodStreak += 1
        if goodStreak >= 300 { upgradeWait = Self.baseUpgradeWait }  // 5 clean minutes: forget old trouble
        guard level > 0, goodStreak >= upgradeWait, now - lastChange >= Double(upgradeWait) else { return nil }
        level -= 1
        goodStreak = 0
        lastChange = now
        lastUpgrade = now
        return current
    }

    /// After a relaunch the first seconds are noisy (keyframe, warm-up): start counting afresh.
    mutating func resetStreaks() {
        badScore = 0
        goodStreak = 0
    }
}
