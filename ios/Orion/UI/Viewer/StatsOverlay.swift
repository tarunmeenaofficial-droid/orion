import SwiftUI

/// Small live stats panel over the stream (toggle: control drawer › Stats, or Settings).
/// Every number is measured on this stream; "≈ latency" adds up the measured parts.
struct StatsOverlay: View {
    @Environment(SessionModel.self) private var session

    var body: some View {
        let s = session.linkStats
        VStack(alignment: .leading, spacing: 2) {
            row("Latency", s.latencyMs.map { "≈\($0) ms" } ?? "–", s.rttMs.map { "ping \($0)" }, color: latencyColor(s.latencyMs))
            row("FPS", "\(s.fps)", s.targetFps > 0 ? "/ \(s.targetFps)" : nil, color: .white)
            row("Bitrate", String(format: "%.1f Mbps", s.mbps), s.targetMbps > 0 ? String(format: "/ %.0f", s.targetMbps) : nil, color: .white)
            row("Loss", String(format: "%.1f%%", s.lossPct), s.lostFrames > 0 ? "\(s.lostFrames) lost" : nil,
                color: s.lossPct >= 2 || s.lostFrames > 0 ? .orange : .white)
            if s.audioMs > 0 { row("Audio", "\(s.audioMs) ms", "buffer", color: s.audioMs <= 60 ? .white : .orange) }
            row("Link", s.band.isEmpty ? "–" : s.band, nil, color: .white)
            if !s.quality.isEmpty {
                row("Stream", s.quality, s.lowered ? "lowered" : nil, color: s.lowered ? .orange : .white)
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .allowsHitTesting(false)  // never steals touches from the desktop
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Stream statistics")
    }

    private func row(_ key: String, _ value: String, _ extra: String?, color: Color) -> some View {
        HStack(spacing: 6) {
            Text(key).foregroundStyle(.white.opacity(0.55)).frame(width: 52, alignment: .leading)
            Text(value).foregroundStyle(color)
            if let extra { Text(extra).foregroundStyle(.white.opacity(0.55)) }
        }
        .lineLimit(1)
    }

    private func latencyColor(_ ms: Int?) -> Color {
        guard let ms else { return .white }
        return ms < 35 ? Theme.green : ms < 70 ? .yellow : .orange
    }
}
