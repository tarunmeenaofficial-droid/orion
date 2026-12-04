import AVFoundation
import CoreMedia
import QuartzCore
import UIKit
import VideoToolbox

/// Cumulative video counters plus a few moving averages. Copied out under a lock once a second.
struct VideoStats {
    var framesShown = 0       // decoded and handed to the display
    var lostFrames = 0        // frame-number gaps: frames that never arrived intact
    var queueDrops = 0        // compressed frames dropped because the decoder fell behind
    var displayDrops = 0      // decoded frames replaced by a newer one before the screen showed them
    var decodeErrors = 0
    var bytesReceived: Int64 = 0
    var hostLatencyMs = 0.0   // PC capture + encode time of the latest frame (Sunshine reports it)
    var decodeMs = 0.0        // VideoToolbox decode time (moving average)
    var pipelineMs = 0.0      // first packet received -> frame handed to the screen (moving average)
}

/// Video path built for the lowest latency and for never falling over:
///
///   moonlight receive thread ─ submit() ─► [ queue of at most 2 frames ] ─► decode thread
///        copy + Annex-B→AVCC                 full: drop the OLDEST,          VTDecompressionSession
///                                            ask the PC for a keyframe       (real-time, synchronous)
///                                                                                  │
///                                          AVSampleBufferDisplayLayer ◄── decoded picture,
///                                          (shown immediately; if the screen is behind, the
///                                           older decoded picture is flushed, the newest wins)
///
/// Nothing here runs on the main thread, and no queue can grow: lag shows up as skipped frames
/// and a fresh keyframe, never as a growing delay or memory spike.
final class VideoRenderer {
    let layer = AVSampleBufferDisplayLayer()
    /// Compressed frames allowed to wait for the decoder.
    static let maxQueuedFrames = 2

    private let lock = NSLock()
    private var format: CMVideoFormatDescription?
    private var displayFormat: CMVideoFormatDescription?
    private var videoFormat: Int32 = 0
    private var sps: Data?, pps: Data?, vps: Data?
    private(set) var videoSize = CGSize(width: 1920, height: 1080)
    private var worker: DecodeWorker?
    private var lastFrameNumber: Int32 = 0
    private var keyframeNeeded = false  // set by the decoder; the next submit() asks moonlight for an IDR
    private var paused = false          // app in background or speaker mode: receive, don't decode
    private var stats = VideoStats()
    private var frameCount = 0
    private var windowStart = CACurrentMediaTime()
    private var fps: Double = 0
    var onFirstFrame: (() -> Void)?
    private var firstFrameSent = false

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        if #available(iOS 17.0, *) { layer.preventsDisplaySleepDuringVideoPlayback = true }
    }

    var measuredFps: Double { lock.lock(); defer { lock.unlock() }; return fps }
    var droppedFrames: Int { lock.lock(); defer { lock.unlock() }; return stats.queueDrops + stats.displayDrops }
    var snapshot: VideoStats { lock.lock(); defer { lock.unlock() }; return stats }
    /// Stops decoding (the stream and its audio keep running): app in the background, where iOS
    /// tears decoders down, or speaker mode with the screen dark. Resuming asks for a keyframe so
    /// the picture is back within a frame or two instead of showing smeared leftovers.
    func setPaused(_ p: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard p != paused else { return }
        paused = p
        if !p {
            keyframeNeeded = true
            worker?.resetSession()
        }
        Log.info("video: decoding \(p ? "paused" : "resumed")")
    }

    /// Codec actually negotiated for the current stream ("" before the first stream).
    var codecName: String {
        lock.lock(); defer { lock.unlock() }
        return videoFormat == 0 ? "" : (isHEVC ? "HEVC" : "H.264")
    }

    func setup(videoFormat: Int32, width: Int, height: Int) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        worker?.stop()
        self.videoFormat = videoFormat
        videoSize = CGSize(width: width, height: height)
        format = nil
        displayFormat = nil
        sps = nil; pps = nil; vps = nil
        firstFrameSent = false
        lastFrameNumber = 0
        keyframeNeeded = false  // `paused` carries over: SessionModel owns it (background / speaker mode)
        stats = VideoStats()
        frameCount = 0
        windowStart = CACurrentMediaTime()
        fps = 0
        worker = DecodeWorker(
            output: { [weak self] image, receiveUs, decodeMs in self?.display(image, receiveUs: receiveUs, decodeMs: decodeMs) },
            failed: { [weak self] status in self?.decoderFailed(status) })
        DispatchQueue.main.async {
            self.layer.sampleBufferRenderer.flush()
            StreamView.shared.setNeedsLayout()  // re-fit to the negotiated resolution
        }
        return 0
    }

    func cleanup() {
        lock.lock()
        worker?.stop()
        worker = nil
        format = nil
        displayFormat = nil
        lock.unlock()
        DispatchQueue.main.async { self.layer.sampleBufferRenderer.flush(removingDisplayedImage: true) {} }
    }

    private var isHEVC: Bool { (videoFormat & Int32(VIDEO_FORMAT_MASK_H265)) != 0 }

    /// moonlight's receive thread. Returns DR_OK, or DR_NEED_IDR to have moonlight request a
    /// keyframe (it then also skips frames until that keyframe arrives).
    func submit(_ du: UnsafeMutablePointer<DECODE_UNIT>) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        let n = du.pointee.frameNumber
        if lastFrameNumber != 0, n > lastFrameNumber &+ 1 { stats.lostFrames += Int(n &- lastFrameNumber &- 1) }
        lastFrameNumber = n
        stats.bytesReceived += Int64(du.pointee.fullLength)
        if du.pointee.frameHostProcessingLatency > 0 { stats.hostLatencyMs = Double(du.pointee.frameHostProcessingLatency) / 10 }

        var picture = Data(capacity: Int(du.pointee.fullLength))
        var entry = du.pointee.bufferList
        var gotParams = false
        while let e = entry {
            // Copy out of moonlight's buffer: it is freed as soon as this callback returns.
            let raw = UnsafeRawBufferPointer(start: UnsafeRawPointer(e.pointee.data), count: Int(e.pointee.length))
            let buf = Data(raw)
            switch e.pointee.bufferType {
            case Int32(BUFFER_TYPE_SPS): sps = VideoRenderer.stripStartCode(buf); gotParams = true
            case Int32(BUFFER_TYPE_PPS): pps = VideoRenderer.stripStartCode(buf); gotParams = true
            case Int32(BUFFER_TYPE_VPS): vps = VideoRenderer.stripStartCode(buf); gotParams = true
            default: picture.append(buf)
            }
            entry = e.pointee.next
        }
        if gotParams || format == nil {
            if !makeFormat() { return Int32(DR_NEED_IDR) }
        }
        guard let format, let worker, !picture.isEmpty else { return Int32(DR_OK) }
        if paused {
            // Parameter sets above stay current; pictures are skipped. The stream still counts as
            // "picture arriving" so a relaunch in speaker mode isn't mistaken for a dead stream.
            if !firstFrameSent, let fire = onFirstFrame {
                firstFrameSent = true
                DispatchQueue.main.async { fire() }
            }
            return Int32(DR_OK)
        }
        guard let sample = VideoRenderer.sampleBuffer(annexB: picture, format: format) else { return Int32(DR_NEED_IDR) }
        let isIDR = du.pointee.frameType == Int32(FRAME_TYPE_IDR)
        if isIDR { keyframeNeeded = false }

        let dropped = worker.push(DecodeWorker.Frame(sample: sample, isIDR: isIDR, receiveUs: du.pointee.receiveTimeUs, format: format))
        if dropped {
            stats.queueDrops += 1
            if stats.queueDrops % 30 == 1 { Log.warn("video: decoder behind, dropped \(stats.queueDrops) frames (keyframe requested)") }
            return Int32(DR_NEED_IDR)
        }
        if keyframeNeeded {
            keyframeNeeded = false
            return Int32(DR_NEED_IDR)
        }
        return Int32(DR_OK)
    }

    /// Decode thread: a frame failed to decode (lost reference, iOS reset the decoder after the
    /// app was in the background, ...). The decoder already skips to the next keyframe; ask for one.
    private func decoderFailed(_ status: OSStatus) {
        lock.lock()
        stats.decodeErrors += 1
        keyframeNeeded = true
        let count = stats.decodeErrors
        lock.unlock()
        if count % 30 == 1 { Log.warn("video: decode error \(status) (#\(count)), waiting for a keyframe") }
    }

    /// Decode thread (VideoToolbox output): wrap the decoded picture and show it now.
    private func display(_ image: CVImageBuffer, receiveUs: UInt64, decodeMs: Double) {
        lock.lock()
        if displayFormat == nil || !CMVideoFormatDescriptionMatchesImageBuffer(displayFormat!, imageBuffer: image) {
            var f: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &f)
            displayFormat = f
        }
        let fmt = displayFormat
        lock.unlock()
        guard let fmt else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: fmt,
                                                       sampleTiming: &timing, sampleBufferOut: &sb) == noErr, let sb else { return }
        VideoRenderer.markDisplayImmediately(sb)

        let renderer = layer.sampleBufferRenderer
        var displayDropped = false
        if renderer.status == .failed {
            Log.warn("video display failed: \(renderer.error?.localizedDescription ?? "?"); resetting")
            renderer.flush()
        } else if !renderer.isReadyForMoreMediaData {
            renderer.flush()  // the screen is behind: drop the older picture, show this one
            displayDropped = true
        }
        renderer.enqueue(sb)

        lock.lock()
        if displayDropped { stats.displayDrops += 1 }
        stats.framesShown += 1
        stats.decodeMs = stats.decodeMs == 0 ? decodeMs : stats.decodeMs * 0.9 + decodeMs * 0.1
        let nowUs = LiGetMicroseconds()
        if receiveUs > 0, nowUs > receiveUs {
            let ms = Double(nowUs - receiveUs) / 1000
            if ms < 1000 { stats.pipelineMs = stats.pipelineMs == 0 ? ms : stats.pipelineMs * 0.9 + ms * 0.1 }
        }
        frameCount += 1
        let now = CACurrentMediaTime()
        if now - windowStart >= 1 {
            fps = Double(frameCount) / (now - windowStart)
            frameCount = 0
            windowStart = now
        }
        var fire: (() -> Void)?
        if !firstFrameSent {
            firstFrameSent = true
            fire = onFirstFrame
        }
        lock.unlock()
        if let fire { DispatchQueue.main.async { fire() } }
    }

    private func makeFormat() -> Bool {
        var desc: CMFormatDescription?
        var status: OSStatus = -1
        if isHEVC {
            guard let vps, let sps, let pps else { return false }
            status = VideoRenderer.withPointers([vps, sps, pps]) { ptrs, sizes in
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: 3, parameterSetPointers: ptrs,
                                                                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil,
                                                                    formatDescriptionOut: &desc)
            }
        } else {
            guard let sps, let pps else { return false }
            status = VideoRenderer.withPointers([sps, pps]) { ptrs, sizes in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: ptrs,
                                                                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
            }
        }
        guard status == noErr, let desc else {
            Log.error("format description failed: \(status)")
            return false
        }
        format = desc
        return true
    }

    private static func withPointers(_ sets: [Data], _ body: (UnsafePointer<UnsafePointer<UInt8>>, UnsafePointer<Int>) -> OSStatus) -> OSStatus {
        guard !sets.isEmpty, !sets.contains(where: { $0.isEmpty }) else { return -12712 }  // kCMFormatDescriptionError_InvalidParameter
        let copies = sets.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { copies.forEach { $0.deallocate() } }
        let ptrs = copies.map { UnsafePointer($0) }
        let sizes = sets.map { $0.count }
        return ptrs.withUnsafeBufferPointer { p in sizes.withUnsafeBufferPointer { s in body(p.baseAddress!, s.baseAddress!) } }
    }

    /// Removes a leading 00 00 01 / 00 00 00 01 start code.
    static func stripStartCode(_ d: Data) -> Data {
        let b = [UInt8](d)
        if b.count >= 4, b[0] == 0, b[1] == 0, b[2] == 0, b[3] == 1 { return Data(b[4...]) }
        if b.count >= 3, b[0] == 0, b[1] == 0, b[2] == 1 { return Data(b[3...]) }
        return Data(b)
    }

    /// Converts an Annex-B access unit (start-code separated NAL units) to AVCC (4-byte lengths).
    static func annexBToAVCC(_ d: Data) -> Data {
        let bytes = [UInt8](d)
        var starts: [(Int, Int)] = []  // (startCodePos, payloadPos)
        var i = 0
        while i + 3 <= bytes.count {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 { starts.append((i, i + 3)); i += 3; continue }
                if i + 4 <= bytes.count, bytes[i + 2] == 0, bytes[i + 3] == 1 { starts.append((i, i + 4)); i += 4; continue }
            }
            i += 1
        }
        if starts.isEmpty {  // already a single raw NAL
            var out = Data(capacity: bytes.count + 4)
            let n = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: n) { out.append(contentsOf: $0) }
            out.append(contentsOf: bytes)
            return out
        }
        var out = Data(capacity: bytes.count + starts.count)
        for (k, s) in starts.enumerated() {
            let end = k + 1 < starts.count ? starts[k + 1].0 : bytes.count
            let len = UInt32(end - s.1).bigEndian
            withUnsafeBytes(of: len) { out.append(contentsOf: $0) }
            out.append(contentsOf: bytes[s.1..<end])
        }
        return out
    }

    static func sampleBuffer(annexB: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        let avcc = annexBToAVCC(annexB)
        var block: CMBlockBuffer?
        let count = avcc.count
        guard count > 0,
              CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                          offsetIntoDestination: 0, dataLength: count) }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return nil }
        return sample
    }

    static func markDisplayImmediately(_ sample: CMSampleBuffer) {
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
    }
}

/// Owns the decode thread, its tiny frame queue and the VideoToolbox session. One per stream.
final class DecodeWorker {
    struct Frame {
        let sample: CMSampleBuffer
        let isIDR: Bool
        let receiveUs: UInt64
        let format: CMVideoFormatDescription
    }

    private let cond = NSCondition()
    private var queue: [Frame] = []
    private var alive = true
    private var waitingForKeyframe = false
    private var needsReset = false
    private var session: VTDecompressionSession?
    private let output: (CVImageBuffer, UInt64, Double) -> Void
    private let failed: (OSStatus) -> Void

    init(output: @escaping (CVImageBuffer, UInt64, Double) -> Void, failed: @escaping (OSStatus) -> Void) {
        self.output = output
        self.failed = failed
        let t = Thread { [self] in self.run() }  // the thread keeps the worker alive until stop()
        t.name = "orion.video.decode"
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// Adds a frame. Returns true if an older frame had to be dropped to stay within the cap.
    func push(_ f: Frame) -> Bool {
        cond.lock()
        defer { cond.unlock() }
        guard alive else { return false }
        var dropped = false
        if f.isIDR {
            queue.removeAll()  // a keyframe makes everything queued before it obsolete
        } else if queue.count >= VideoRenderer.maxQueuedFrames {
            queue.removeFirst()  // drop the oldest; moonlight is asked for a keyframe
            dropped = true
            waitingForKeyframe = true  // frames after a gap would decode as smeared garbage
        }
        queue.append(f)
        cond.signal()
        return dropped
    }

    /// Recreate the VideoToolbox session before the next frame (iOS invalidates it in the background).
    func resetSession() {
        cond.lock()
        needsReset = true
        waitingForKeyframe = true
        queue.removeAll()
        cond.unlock()
    }

    func stop() {
        cond.lock()
        alive = false
        queue.removeAll()
        cond.broadcast()
        cond.unlock()
    }

    private func run() {
        while true {
            cond.lock()
            while queue.isEmpty && alive { cond.wait() }
            if !alive {
                cond.unlock()
                break
            }
            let f = queue.removeFirst()
            let reset = needsReset
            needsReset = false
            var skip = false
            if waitingForKeyframe {
                if f.isIDR { waitingForKeyframe = false } else { skip = true }
            }
            cond.unlock()
            if reset, let s = session {
                VTDecompressionSessionInvalidate(s)
                session = nil
            }
            if !skip { autoreleasepool { decode(f) } }
        }
        if let s = session { VTDecompressionSessionInvalidate(s) }
        session = nil
    }

    private func makeSession(_ format: CMVideoFormatDescription) -> Bool {
        if let s = session {
            if VTDecompressionSessionCanAcceptFormatDescription(s, formatDescription: format) { return true }
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        var s: VTDecompressionSession?
        let st = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: nil,
                                              imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
                                              decompressionSessionOut: &s)
        guard st == noErr, let s else {
            Log.error("video: decoder session failed (\(st))")
            return false
        }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = s
        return true
    }

    private func decode(_ f: Frame) {
        guard makeSession(f.format), let session else {
            markBroken(-1)
            return
        }
        let start = CACurrentMediaTime()
        var info = VTDecodeInfoFlags()
        let receiveUs = f.receiveUs
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: f.sample, flags: [], infoFlagsOut: &info) {
            [weak self] st, _, image, _, _ in
            guard let self else { return }
            if st == noErr, let image {
                self.output(image, receiveUs, (CACurrentMediaTime() - start) * 1000)
            } else if st != noErr {
                self.markBroken(st)
            }
        }
        if status != noErr {
            if status == kVTInvalidSessionErr {  // iOS tears decoders down in the background
                VTDecompressionSessionInvalidate(session)
                self.session = nil
            }
            markBroken(status)
        }
    }

    private func markBroken(_ st: OSStatus) {
        cond.lock()
        waitingForKeyframe = true
        cond.unlock()
        failed(st)
    }
}
