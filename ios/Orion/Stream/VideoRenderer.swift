import AVFoundation
import CoreMedia
import QuartzCore
import UIKit

/// Hardware video path: Annex-B H.264/HEVC from moonlight-common-c → AVCC sample buffers →
/// AVSampleBufferDisplayLayer (VideoToolbox decode, displayed immediately, no extra copies).
/// Called on moonlight's receive thread; never touches SwiftUI state per frame.
final class VideoRenderer {
    let layer = AVSampleBufferDisplayLayer()
    private var format: CMVideoFormatDescription?
    private var videoFormat: Int32 = 0
    private let lock = NSLock()
    private var sps: Data?, pps: Data?, vps: Data?
    private(set) var videoSize = CGSize(width: 1920, height: 1080)

    // Real statistics (no placeholders): frames rendered per second and host processing latency.
    private var frameCount = 0
    private var windowStart = CACurrentMediaTime()
    private(set) var measuredFps: Double = 0
    private(set) var hostLatencyMs: Double = 0
    var onFirstFrame: (() -> Void)?
    private var firstFrameSent = false
    private(set) var droppedFrames = 0

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        if #available(iOS 17.0, *) { layer.preventsDisplaySleepDuringVideoPlayback = true }
    }

    func setup(videoFormat: Int32, width: Int, height: Int) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        self.videoFormat = videoFormat
        videoSize = CGSize(width: width, height: height)
        format = nil
        sps = nil; pps = nil; vps = nil
        firstFrameSent = false
        DispatchQueue.main.async {
            self.layer.sampleBufferRenderer.flush()
            StreamView.shared.setNeedsLayout()  // re-fit to the negotiated resolution
        }
        return 0
    }

    func cleanup() {
        lock.lock()
        format = nil
        lock.unlock()
        DispatchQueue.main.async { self.layer.sampleBufferRenderer.flush(removingDisplayedImage: true) {} }
    }

    private var isHEVC: Bool { (videoFormat & Int32(VIDEO_FORMAT_MASK_H265)) != 0 }

    /// Returns DR_OK or DR_NEED_IDR.
    func submit(_ du: UnsafeMutablePointer<DECODE_UNIT>) -> Int32 {
        lock.lock()
        defer { lock.unlock() }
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
        guard let format, !picture.isEmpty else { return Int32(DR_OK) }
        guard let sample = VideoRenderer.sampleBuffer(annexB: picture, format: format) else { return Int32(DR_NEED_IDR) }

        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed {
            Log.warn("video renderer failed: \(renderer.error?.localizedDescription ?? "?"); requesting IDR")
            renderer.flush()
            return Int32(DR_NEED_IDR)
        }
        // Back-pressure: if the decoder is behind (busy scenes, app in background), drop instead of
        // queueing without limit - an unbounded queue grows memory until iOS kills the app.
        if !renderer.isReadyForMoreMediaData {
            droppedFrames += 1
            if droppedFrames % 60 == 1 { Log.warn("video: decoder behind, dropped \(droppedFrames) frames") }
            renderer.flush()
            return Int32(DR_NEED_IDR)
        }
        renderer.enqueue(sample)

        hostLatencyMs = Double(du.pointee.frameHostProcessingLatency) / 10
        frameCount += 1
        let now = CACurrentMediaTime()
        if now - windowStart >= 1 {
            measuredFps = Double(frameCount) / (now - windowStart)
            frameCount = 0
            windowStart = now
        }
        if !firstFrameSent {
            firstFrameSent = true
            let cb = onFirstFrame
            DispatchQueue.main.async { cb?() }
        }
        return Int32(DR_OK)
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
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
