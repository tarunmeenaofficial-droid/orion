import Foundation
import Observation

enum RoutePreference: String, CaseIterable, Identifiable {
    case internetFirst, lanFirst, fastest
    var id: String { rawValue }
    var label: String {
        switch self {
        case .internetFirst: return "Internet first"
        case .lanFirst: return "LAN first"
        case .fastest: return "Fastest"
        }
    }
}

enum AudioOutput: String, CaseIterable, Identifiable {
    case iphone, laptop, both
    var id: String { rawValue }
    var label: String {
        switch self {
        case .iphone: return "iPhone"
        case .laptop: return "Laptop"
        case .both: return "Both"
        }
    }
}

enum AudioQuality: String, CaseIterable, Identifiable {
    case adaptive, high
    var id: String { rawValue }
    var label: String { self == .adaptive ? "Adaptive" : "High" }
}

enum StreamResolution: String, CaseIterable, Identifiable {
    case p720 = "1280x720", p1080 = "1920x1080", p1440 = "2560x1440"
    var id: String { rawValue }
    var size: (Int, Int) {
        let p = rawValue.split(separator: "x").compactMap { Int($0) }
        return (p[0], p[1])
    }
    var label: String {
        switch self {
        case .p720: return "720p"
        case .p1080: return "1080p"
        case .p1440: return "1440p"
        }
    }
}

enum HostEncoder: String, CaseIterable, Identifiable {
    case auto, quicksync, nvenc
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "Auto"
        case .quicksync: return "Intel Quick Sync"
        case .nvenc: return "NVIDIA NVENC"
        }
    }
}

/// User preferences (UserDefaults). Security material never lives here.
@Observable
final class AppSettings {
    static let shared = AppSettings()
    private let d = UserDefaults.standard

    var autoConnect: Bool { didSet { d.set(autoConnect, forKey: "autoConnect") } }
    var routePreference: RoutePreference { didSet { d.set(routePreference.rawValue, forKey: "route") } }
    var offlineFallback: Bool { didSet { d.set(offlineFallback, forKey: "offlineFallback") } }
    var resolution: StreamResolution { didSet { d.set(resolution.rawValue, forKey: "resolution") } }
    var fps: Int { didSet { d.set(fps, forKey: "fps") } }
    var bitrateKbps: Int { didSet { d.set(bitrateKbps, forKey: "bitrate") } }  // 0 = automatic
    var preferHEVC: Bool { didSet { d.set(preferHEVC, forKey: "hevc") } }
    /// Lower bitrate/resolution when Wi-Fi gets busy instead of lagging, and go back up after.
    var adaptiveQuality: Bool { didSet { d.set(adaptiveQuality, forKey: "adaptiveQuality") } }
    /// Small live stats overlay on the stream (latency, fps, bitrate, loss, Wi-Fi band).
    var showStats: Bool { didSet { d.set(showStats, forKey: "showStats") } }
    /// Turbo transfer: pause the desktop picture while files are moving so they get the whole link.
    var turboTransfers: Bool { didSet { d.set(turboTransfers, forKey: "turboTransfers") } }
    var audioOutput: AudioOutput { didSet { d.set(audioOutput.rawValue, forKey: "audioOut") } }
    var audioQuality: AudioQuality { didSet { d.set(audioQuality.rawValue, forKey: "audioQ") } }
    var pointerSpeed: Double { didSet { d.set(pointerSpeed, forKey: "pointerSpeed") } }
    var tapToClick: Bool { didSet { d.set(tapToClick, forKey: "tapToClick") } }
    var haptics: Bool { didSet { d.set(haptics, forKey: "haptics") } }
    var showGestureHelp: Bool { didSet { d.set(showGestureHelp, forKey: "gestureHelp") } }
    var reconnectAfterManualDisconnect: Bool { didSet { d.set(reconnectAfterManualDisconnect, forKey: "reconnectManual") } }

    private init() {
        d.register(defaults: ["autoConnect": true, "route": RoutePreference.lanFirst.rawValue, "offlineFallback": true,
                              "resolution": StreamResolution.p1080.rawValue, "fps": 60, "bitrate": 0, "hevc": true,
                              "audioOut": AudioOutput.iphone.rawValue, "audioQ": AudioQuality.high.rawValue,
                              "pointerSpeed": 1.0, "tapToClick": true, "haptics": true, "gestureHelp": true,
                              "reconnectManual": false, "adaptiveQuality": true, "showStats": false,
                              "turboTransfers": true])
        autoConnect = d.bool(forKey: "autoConnect")
        routePreference = RoutePreference(rawValue: d.string(forKey: "route") ?? "") ?? .lanFirst
        offlineFallback = d.bool(forKey: "offlineFallback")
        resolution = StreamResolution(rawValue: d.string(forKey: "resolution") ?? "") ?? .p1080
        fps = d.integer(forKey: "fps")
        bitrateKbps = d.integer(forKey: "bitrate")
        preferHEVC = d.bool(forKey: "hevc")
        adaptiveQuality = d.bool(forKey: "adaptiveQuality")
        showStats = d.bool(forKey: "showStats")
        turboTransfers = d.bool(forKey: "turboTransfers")
        audioOutput = AudioOutput(rawValue: d.string(forKey: "audioOut") ?? "") ?? .iphone
        audioQuality = AudioQuality(rawValue: d.string(forKey: "audioQ") ?? "") ?? .high
        pointerSpeed = d.double(forKey: "pointerSpeed")
        tapToClick = d.bool(forKey: "tapToClick")
        haptics = d.bool(forKey: "haptics")
        showGestureHelp = d.bool(forKey: "gestureHelp")
        reconnectAfterManualDisconnect = d.bool(forKey: "reconnectManual")
    }

    /// Bitrate actually requested: explicit value, or a sensible default for resolution/fps/route.
    func effectiveBitrate(remote: Bool) -> Int {
        if bitrateKbps > 0 { return bitrateKbps }
        let (w, h) = resolution.size
        let pixelsPerSec = Double(w * h * fps)
        // ~0.1 bit/pixel for desktop content (sharp text) on LAN, less over the Internet.
        let kbps = Int(pixelsPerSec * (remote ? 0.06 : 0.1) / 1000)
        return min(max(kbps, 5_000), remote ? 25_000 : 60_000)
    }
}
