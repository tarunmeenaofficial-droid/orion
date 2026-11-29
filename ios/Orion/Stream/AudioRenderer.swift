import AVFoundation
import Copus
import os

/// Windows system audio on the iPhone: Opus (48 kHz stereo, decoded with libopus) →
/// adaptive jitter buffer → AVAudioEngine.
///
/// Wi-Fi delivers audio in bursts, so the buffer starts at 60 ms and grows (up to 200 ms) each time
/// it runs dry; it only drops audio when it is far behind. That removes the crackle / "thin" sound
/// a too-small buffer produces. All shared state is behind one lock; the decoder's lifetime is
/// guarded too, so a reconnect can never free it while a packet is being decoded.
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
    private var targetMs = 60
    private var cleanStreak = 0  // frames rendered without an underrun (to shrink the buffer again)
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
        readPos = 0; writePos = 0; fill = 0; priming = true; targetMs = 60; cleanStreak = 0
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
            try session.setPreferredIOBufferDuration(0.01)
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
        let available = priming ? 0 : min(fill, needed)
        let start = readPos
        ring.withUnsafeBufferPointer { src in
            // No allocation on the real-time audio thread.
            for c in 0..<min(ch, abl.count) {
                guard let out = abl[c].mData?.assumingMemoryBound(to: Float.self) else { continue }
                var idx = c
                for f in 0..<frames {
                    out[f] = idx < available ? src[(start + idx) % cap] : 0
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
            targetMs = min(targetMs + 20, 200)
        } else if !priming {
            cleanStreak += frames
            if cleanStreak > sampleRate * 30 && targetMs > 60 {  // 30 s smooth: lower latency again
                targetMs -= 10
                cleanStreak = 0
            }
        }
        os_unfair_lock_unlock(lock)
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
