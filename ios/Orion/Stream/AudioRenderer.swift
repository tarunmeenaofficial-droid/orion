import AVFoundation
import Copus
import os

/// Windows system audio on the iPhone: Opus (48 kHz stereo, decoded with libopus) →
/// bounded jitter buffer → AVAudioEngine. Target ~40 ms buffered, hard cap 150 ms (oldest
/// samples dropped) so audio never drifts behind the picture.
final class AudioRenderer {
    private var decoder: OpaquePointer?
    private var engine: AVAudioEngine?
    private var channels = 2
    private var samplesPerFrame = 240
    private let sampleRate = 48_000

    // Interleaved float ring buffer, guarded by an unfair lock (short critical sections only).
    private var ring = [Float](repeating: 0, count: 48_000 * 2)  // 500 ms stereo
    private var readPos = 0, writePos = 0, fill = 0
    private let lock: UnsafeMutablePointer<os_unfair_lock_s> = {
        let p = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
        p.initialize(to: os_unfair_lock_s())
        return p
    }()
    private var scratch = [Float](repeating: 0, count: 5760 * 8)  // decode buffer, reused (audio thread only)

    deinit { lock.deallocate() }
    private var priming = true
    private var targetFrames: Int { sampleRate * 40 / 1000 }
    private var maxFrames: Int { sampleRate * 150 / 1000 }

    /// When false (output = laptop only) packets are discarded without decoding.
    var playLocally = true
    private(set) var underruns = 0
    private var observers: [NSObjectProtocol] = []

    func setup(sampleRate: Int32, channels: Int32, streams: Int32, coupled: Int32, samplesPerFrame: Int32,
               mapping: UnsafePointer<UInt8>) -> Int32 {
        var err: Int32 = 0
        decoder = opus_multistream_decoder_create(sampleRate, channels, streams, coupled, mapping, &err)
        guard err == OPUS_OK, decoder != nil else {
            Log.error("opus decoder create failed: \(err)")
            return -1
        }
        self.channels = Int(channels)
        self.samplesPerFrame = Int(samplesPerFrame)
        DispatchQueue.main.async { self.startEngine() }
        return 0
    }

    private func startEngine() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setPreferredIOBufferDuration(0.005)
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
        do {
            try engine.start()
        } catch {
            Log.error("audio engine start: \(error.localizedDescription)")
        }
        self.engine = engine
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            guard let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
            try? AVAudioSession.sharedInstance().setActive(true)
            try? self?.engine?.start()  // resume after a call/Siri
        })
        observers.append(nc.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            try? self?.engine?.start()  // route change (AirPods connected/disconnected)
        })
    }

    func decodeAndPlay(_ data: UnsafePointer<CChar>, _ length: Int32) {
        guard playLocally, let decoder else { return }
        let n = data.withMemoryRebound(to: UInt8.self, capacity: Int(length)) { p in
            scratch.withUnsafeMutableBufferPointer { opus_multistream_decode_float(decoder, p, length, $0.baseAddress!, 5760, 0) }
        }
        guard n > 0 else { return }
        let total = Int(n) * channels
        os_unfair_lock_lock(lock)
        let cap = ring.count
        for i in 0..<total {
            ring[writePos] = scratch[i]
            writePos = (writePos + 1) % cap
        }
        fill += total
        if fill > cap { fill = cap; readPos = writePos }
        // Latency cap: never let buffered audio grow beyond ~150 ms.
        let maxSamples = maxFrames * channels
        if fill > maxSamples {
            let drop = fill - targetFrames * channels
            readPos = (readPos + drop) % cap
            fill -= drop
        }
        os_unfair_lock_unlock(lock)
    }

    private func render(frames: Int, abl: UnsafeMutableAudioBufferListPointer) {
        os_unfair_lock_lock(lock)
        let cap = ring.count
        let needed = frames * channels
        if priming && fill >= targetFrames * channels { priming = false }
        let available = priming ? 0 : min(fill, needed)
        for f in 0..<frames {
            for c in 0..<min(channels, abl.count) {
                let out = abl[c].mData!.assumingMemoryBound(to: Float.self)
                let idx = f * channels + c
                if idx < available {
                    out[f] = ring[(readPos + idx) % cap]
                } else {
                    out[f] = 0
                }
            }
        }
        readPos = (readPos + available) % cap
        fill -= available
        if !priming && available < needed {  // underrun: re-prime to avoid crackling
            underruns += 1
            priming = true
        }
        os_unfair_lock_unlock(lock)
    }

    func cleanup() {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        let e = engine
        engine = nil
        DispatchQueue.main.async { e?.stop() }
        if let d = decoder { opus_multistream_decoder_destroy(d) }
        decoder = nil
        os_unfair_lock_lock(lock)
        readPos = 0; writePos = 0; fill = 0; priming = true
        os_unfair_lock_unlock(lock)
    }
}
