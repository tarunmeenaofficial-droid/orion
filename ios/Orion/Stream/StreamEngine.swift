import Foundation
import UIKit

struct StreamConfig {
    var address: String
    var appVersion: String
    var gfeVersion: String?
    var rtspSessionUrl: String?
    var codecSupport: Int32
    var width: Int, height: Int, fps: Int
    var bitrateKbps: Int
    var remote: Bool
    var hevc: Bool
    var riKey: Data
    var riKeyId: UInt32
}

enum StreamEvent {
    case started
    case firstFrame
    case poorConnection(Bool)
    case terminated(code: Int32, graceful: Bool)
}

/// Owns the single moonlight-common-c session (the library is process-global).
final class StreamEngine {
    static let shared = StreamEngine()
    let video = VideoRenderer()
    let audio = AudioRenderer()
    var onEvent: ((StreamEvent) -> Void)?
    private(set) var running = false
    private(set) var stageError: String?
    private var cStrings: [UnsafeMutablePointer<CChar>] = []
    private let stopQueue = DispatchQueue(label: "orion.stream.stop")
    /// In-flight LiStopConnection; a new start always waits for it (the C library is a singleton).
    private var stopping: Task<Void, Never>?

    private init() {
        video.onFirstFrame = { [weak self] in self?.onEvent?(.firstFrame) }
    }

    var networkRtt: (rtt: UInt32, variance: UInt32)? {
        guard running else { return nil }
        var rtt: UInt32 = 0, v: UInt32 = 0
        return LiGetEstimatedRttInfo(&rtt, &v) ? (rtt, v) : nil
    }

    /// Starts streaming; returns when the connection is established (or throws).
    func start(_ cfg: StreamConfig) async throws {
        if running { await stop() }
        await stopping?.value
        stageError = nil
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        var cb = OrionStreamCallbacks()
        cb.ctx = ctx
        cb.videoSetup = { ctx, fmt, w, h, _ in
            Unmanaged<StreamEngine>.fromOpaque(ctx!).takeUnretainedValue().video.setup(videoFormat: fmt, width: Int(w), height: Int(h))
        }
        cb.videoCleanup = { ctx in Unmanaged<StreamEngine>.fromOpaque(ctx!).takeUnretainedValue().video.cleanup() }
        cb.submitDecodeUnit = { ctx, du in Unmanaged<StreamEngine>.fromOpaque(ctx!).takeUnretainedValue().video.submit(du!) }
        cb.audioInit = { ctx, rate, ch, streams, coupled, spf, mapping in
            Unmanaged<StreamEngine>.fromOpaque(ctx!).takeUnretainedValue().audio.setup(sampleRate: rate, channels: ch, streams: streams,
                                                                                      coupled: coupled, samplesPerFrame: spf, mapping: mapping!)
        }
        cb.audioCleanup = { ctx in Unmanaged<StreamEngine>.fromOpaque(ctx!).takeUnretainedValue().audio.cleanup() }
        cb.audioSample = { ctx, data, len in
            // data is NULL when a packet was lost on Wi-Fi: the decoder then conceals the gap.
            Unmanaged<StreamEngine>.fromOpaque(ctx!).takeUnretainedValue().audio.decodeAndPlay(data, len)
        }
        cb.stageFailed = { ctx, stage, err in
            let me = Unmanaged<StreamEngine>.fromOpaque(ctx!).takeUnretainedValue()
            let name = String(cString: LiGetStageName(stage))
            me.stageError = StreamEngine.describe(stage: name, code: err)
            Log.warn("stream stage '\(name)' failed: \(err)")
        }
        cb.connectionStarted = { ctx in
            let me = Unmanaged<StreamEngine>.fromOpaque(ctx!).takeUnretainedValue()
            DispatchQueue.main.async { me.onEvent?(.started) }
        }
        cb.connectionTerminated = { ctx, err in
            let me = Unmanaged<StreamEngine>.fromOpaque(ctx!).takeUnretainedValue()
            DispatchQueue.main.async { me.onEvent?(.terminated(code: err, graceful: err == ML_ERROR_GRACEFUL_TERMINATION)) }
        }
        cb.connectionStatus = { ctx, status in
            let me = Unmanaged<StreamEngine>.fromOpaque(ctx!).takeUnretainedValue()
            DispatchQueue.main.async { me.onEvent?(.poorConnection(status == CONN_STATUS_POOR)) }
        }
        cb.log = { _, msg in if let msg { Log.info("moonlight: \(String(cString: msg))") } }

        freeStrings()
        func c(_ s: String?) -> UnsafePointer<CChar>? {
            guard let s, let p = strdup(s) else { return nil }
            cStrings.append(p)
            return UnsafePointer(p)
        }
        var p = OrionStreamParams()
        p.address = c(cfg.address)
        p.appVersion = c(cfg.appVersion)
        p.gfeVersion = c(cfg.gfeVersion)
        p.rtspSessionUrl = c(cfg.rtspSessionUrl)
        p.serverCodecModeSupport = cfg.codecSupport
        p.width = Int32(cfg.width)
        p.height = Int32(cfg.height)
        p.fps = Int32(cfg.fps)
        p.bitrateKbps = Int32(cfg.bitrateKbps)
        p.remote = cfg.remote ? 1 : 0
        // H.264 always; HEVC Main 8-bit when preferred and the host supports it. AV1 is not
        // negotiated in v1 (see docs/DECISIONS.md).
        var formats = Int32(VIDEO_FORMAT_H264)
        if cfg.hevc && (cfg.codecSupport & Int32(SCM_HEVC)) != 0 { formats |= Int32(VIDEO_FORMAT_H265) }
        p.supportedVideoFormats = formats
        p.refreshRateX100 = Int32(UIScreen.main.maximumFramesPerSecond * 100)
        _ = withUnsafeMutableBytes(of: &p.riKey) { dst in cfg.riKey.prefix(16).copyBytes(to: dst) }
        p.riKeyId = cfg.riKeyId
        InputSender.shared.enabled = false

        let rc: Int32 = await withCheckedContinuation { cont in
            let params = p, callbacks = cb
            let t = Thread {
                var pp = params, cc = callbacks
                cont.resume(returning: orion_stream_start(&pp, &cc))
            }
            t.qualityOfService = .userInteractive
            t.start()
        }
        guard rc == 0 else {
            orion_stream_stop()
            freeStrings()
            throw SunshineError(message: stageError ?? "Could not start the video stream (error \(rc)).")
        }
        running = true
        await MainActor.run { InputSender.shared.enabled = true }
    }

    func stop() async {
        guard running else {
            await stopping?.value
            return
        }
        running = false
        await MainActor.run {
            InputSender.shared.releaseAll()
            InputSender.shared.enabled = false
        }
        let q = stopQueue
        let t = Task {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                q.async {
                    orion_stream_stop()
                    cont.resume()
                }
            }
        }
        stopping = t
        await t.value
        freeStrings()
    }

    private func freeStrings() {
        cStrings.forEach { free($0) }
        cStrings.removeAll()
    }

    static func describe(stage: String, code: Int32) -> String {
        let s = stage.lowercased()
        if s.contains("rtsp") { return "The PC refused the stream (Sunshine busy or firewall blocking TCP 48010)." }
        if s.contains("video") || s.contains("audio") || s.contains("control") || s.contains("input") {
            return "The stream could not get through (firewall blocking UDP 47998-48000?)."
        }
        return "Streaming failed at '\(stage)' (\(code))."
    }
}
