import AVFoundation
import Copus
import os

/// Windows system audio on the iPhone: Opus (48 kHz stereo, decoded with libopus) →
/// adaptive jitter buffer → AVAudioEngine.
///
/// Latency vs. smoothness: the buffer starts small (40 ms on the LAN / phone hotspot, 80 ms over the
/// internet) and grows by 20 ms each time it runs dry (max 160 ms), so bursts on Wi-Fi don't crackle;
/// after 15 s without a dropout it shrinks again. A trimmer keeps the *actual* delay at the target:
/// when more audio sits in the buffer than needed for half a second (a Wi-Fi burst, or the PC's
/// clock running slightly fast), the excess is skipped in ≤10 ms steps with a short crossfade. Without
/// it the delay could creep up to target + 150 ms and the sound would lag behind the picture.
/// All shared state is behind one lock; the decoder's lifetime is guarded too, so a reconnect can
/// never free it while a packet is being decoded.
final class AudioRenderer {
    private var decoder: OpaquePointer?
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var channels = 2
    private var samplesPerFrame = 240
    private let sampleRate = 48_000

    // Interleaved float ring buffer (1 s stereo).
    private var ring = [Float](repeating: 0, count: 48_000 * 2)
    private var readPos = 0, writePos = 0, fill = 0
    private var priming = true
    private var targetMs = 40
    private var minTargetMs = 30
    private var cleanStreak = 0  // frames rendered without an underrun (to shrink the buffer again)
    private var windowMin = Int.max  // smallest fill seen in the current half-second window
    private var windowFrames = 0
    private var dropPending = 0      // interleaved samples still to skip to get back to the target
    private let lock: UnsafeMutablePointer<os_unfair_lock_s> = {
        let p = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        p.initialize(to: os_unfair_lock_s())
        return p
    }()
    private let decoderLock: UnsafeMutablePointer<os_unfair_lock_s> = {
        let p = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        p.initialize(to: os_unfair_lock_s())
        return p
    }()
    private var scratch = [Float](repeating: 0, count: 5760 * 8)  // decode buffer (decoder lock)

    deinit {
        lock.deallocate()
        decoderLock.deallocate()
    }

    /// When false (output = laptop only) packets are discarded without decoding.
    var playLocally = true
    /// Set before a stream starts: true on the LAN / phone hotspot (small buffer), false over the internet.
    var lowLatency = true
    private(set) var trimmedMs = 0  // audio skipped to keep the delay low (diagnostics)
    private(set) var underruns = 0
    private(set) var lostPackets = 0
    private var observers: [NSObjectProtocol] = []  // main thread only

    func setup(sampleRate: Int32, channels: Int32, streams: Int32, coupled: Int32, samplesPerFrame: Int32,
               mapping: UnsafePointer<UInt8>) -> Int32 {
        var err: Int32 = 0
        let d = opus_multistream_decoder_create(sampleRate, channels, streams, coupled, mapping, &err)
        guard err == OPUS_OK, let d else {
            Log.error("opus decoder create failed: \(err)")
            return -1
        }
        os_unfair_lock_lock(decoderLock)
        if let old = decoder { opus_multistream_decoder_destroy(old) }
        decoder = d
        os_unfair_lock_lock(lock)
        self.channels = Int(channels)
        self.samplesPerFrame = Int(samplesPerFrame)
        readPos = 0; writePos = 0; fill = 0; priming = true; cleanStreak = 0
        targetMs = lowLatency ? 40 : 80
        minTargetMs = lowLatency ? 30 : 60
        windowMin = Int.max; windowFrames = 0; dropPending = 0
        os_unfair_lock_unlock(lock)
        os_unfair_lock_unlock(decoderLock)
        Log.info("audio: \(sampleRate) Hz, \(channels) ch, \(samplesPerFrame) samples/packet")
        DispatchQueue.main.async { self.startEngine() }
        return 0
    }

    // MARK: Engine (main thread)

    private func startEngine() {
        stopEngine()
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setPreferredSampleRate(Double(sampleRate))
            try session.setPreferredIOBufferDuration(0.005)  // 5 ms hardware buffer: less delay
            try session.setActive(true)
        } catch {
            Log.warn("audio session: \(error.localizedDescription)")
        }
        let engine = AVAudioEngine()
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: AVAudioChannelCount(channels)) else { return }
        let node = AVAudioSourceNode(format: fmt) { [weak self] _, _, frameCount, abl -> OSStatus in
            self?.render(frames: Int(frameCount), abl: UnsafeMutableAudioBufferListPointer(abl))
            return noErr
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        engine.prepare()
        do {
            try engine.start()
        } catch {
            Log.error("audio engine start: \(error.localizedDescription)")
        }
        self.engine = engine
        sourceNode = node
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            Log.info("audio: interruption ended, restarting")
            self?.restartEngine()
        })
        // A route or hardware format change (AirPods, call, Bluetooth) invalidates the graph: rebuild
        // it rather than restarting the old one (restarting a stale graph can crash AVAudioEngine).
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            Log.info("audio: output changed, rebuilding")
            self?.restartEngine()
        })
        // iOS restarted its audio system (rare, e.g. after a crash in another app): rebuild everything.
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Log.warn("audio: media services were reset, rebuilding")
            self?.restartEngine()
        })
    }

    private func restartEngine() {
        guard engine != nil else { return }
        startEngine()
    }

    private func stopEngine() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        if let e = engine {
            e.stop()
            if let n = sourceNode { e.detach(n) }
        }
        engine = nil
        sourceNode = nil
    }

    // MARK: Data path

    /// `data` is nil (length 0) when moonlight reports a lost packet; Opus then synthesizes the
    /// missing slice (packet-loss concealment) so the sound stays smooth instead of clicking.
    /// (Force-unwrapping that nil was the crash when audio played over busy Wi-Fi.)
    func decodeAndPlay(_ data: UnsafePointer<CChar>?, _ length: Int32) {
        guard playLocally else { return }
        os_unfair_lock_lock(decoderLock)
        guard let decoder else {
            os_unfair_lock_unlock(decoderLock)
            return
        }
        let ch = channels
        let n: Int32
        if let data, length > 0 {
            n = data.withMemoryRebound(to: UInt8.self, capacity: Int(length)) { p in
                scratch.withUnsafeMutableBufferPointer { opus_multistream_decode_float(decoder, p, length, $0.baseAddress!, 5760, 0) }
            }
        } else {
            lostPackets += 1
            let frame = Int32(max(120, min(samplesPerFrame, 5760)))
            n = scratch.withUnsafeMutableBufferPointer { opus_multistream_decode_float(decoder, nil, 0, $0.baseAddress!, frame, 0) }
        }
        guard n > 0 else {
            os_unfair_lock_unlock(decoderLock)
            return
        }
        let total = min(Int(n) * ch, scratch.count)
        os_unfair_lock_lock(lock)
        let cap = ring.count
        scratch.withUnsafeBufferPointer { src in
            ring.withUnsafeMutableBufferPointer { dst in
                var w = writePos
                for i in 0..<total {
                    dst[w] = src[i]
                    w += 1
                    if w == cap { w = 0 }
                }
                writePos = w
            }
        }
        fill += total
        if fill > cap { fill = cap; readPos = writePos }
        // Far behind (e.g. after a long Wi-Fi stall): skip ahead to the target so audio stays in
        // sync with the picture. Small excesses are left alone (no clicks).
        let maxSamples = (targetMs + 150) * sampleRate / 1000 * ch
        if fill > maxSamples {
            let keep = targetMs * sampleRate / 1000 * ch
            let drop = fill - keep
            readPos = (readPos + drop) % cap
            fill = keep
        }
        os_unfair_lock_unlock(lock)
        os_unfair_lock_unlock(decoderLock)
    }

    private func render(frames: Int, abl: UnsafeMutableAudioBufferListPointer) {
        os_unfair_lock_lock(lock)
        let ch = channels
        let cap = ring.count
        let needed = frames * ch
        let target = targetMs * sampleRate / 1000 * ch
        if priming && fill >= target { priming = false }

        // Keep the real delay at the target: measure the lowest fill over half a second; whatever
        // stays above target + 10 ms is surplus delay and is skipped (≤10 ms per callback).
        var fadeFrom = -1
        if !priming {
            windowMin = min(windowMin, fill)
            windowFrames += frames
            if windowFrames >= sampleRate / 2 {
                let slack = 10 * sampleRate / 1000 * ch
                if windowMin != Int.max && windowMin > target + slack { dropPending = windowMin - target }
                windowMin = Int.max
                windowFrames = 0
            }
            if dropPending > 0 {
                var d = min(dropPending, 10 * sampleRate / 1000 * ch, fill - needed)
                d -= d % ch
                if d > 0 {
                    fadeFrom = readPos
                    readPos = (readPos + d) % cap
                    fill -= d
                    dropPending -= d
                    trimmedMs += d / ch * 1000 / sampleRate
                } else {
                    dropPending = 0
                }
            }
        }

        let available = priming ? 0 : min(fill, needed)
        let start = readPos
        let fade = fadeFrom >= 0 ? min(64, frames) : 0
        ring.withUnsafeBufferPointer { src in
            // No allocation on the real-time audio thread.
            for c in 0..<min(ch, abl.count) {
                guard let out = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                var idx = c
                for f in 0..<frames {
                    var v: Float = idx < available ? src[(start + idx) % cap] : 0
                    if f < fade {
                        // Crossfade from the skipped-over audio so the jump doesn't click.
                        let t = Float(f + 1) / Float(fade + 1)
                        v = src[(fadeFrom + idx) % cap] * (1 - t) + v * t
                    }
                    out[f] = v
                    idx += ch
                }
            }
        }
        readPos = (readPos + available) % cap
        fill -= available
        if !priming && available < needed {
            // Ran dry: wait for a bigger cushion next time instead of crackling.
            underruns += 1
            priming = true
            cleanStreak = 0
            dropPending = 0
            windowMin = Int.max
            windowFrames = 0
            targetMs = min(targetMs + 20, 160)
        } else if !priming {
            cleanStreak += frames
            if cleanStreak > sampleRate * 15 && targetMs > minTargetMs {  // 15 s smooth: lower latency again
                targetMs = max(targetMs - 10, minTargetMs)
                cleanStreak = 0
            }
        }
        os_unfair_lock_unlock(lock)
    }

    /// Current buffer target in ms (diagnostics / stats overlay).
    var bufferMs: Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return targetMs
    }

    func cleanup() {
        os_unfair_lock_lock(decoderLock)
        if let d = decoder { opus_multistream_decoder_destroy(d) }
        decoder = nil
        os_unfair_lock_unlock(decoderLock)
        os_unfair_lock_lock(lock)
        readPos = 0; writePos = 0; fill = 0; priming = true
        os_unfair_lock_unlock(lock)
        DispatchQueue.main.async { self.stopEngine() }
    }
}
