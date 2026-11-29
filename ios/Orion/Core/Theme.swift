import SwiftUI
import os

/// Design tokens from the ORION spec (section 02). System colors are used where they fit.
enum Theme {
    static let background = Color(red: 0x0B / 255, green: 0x0F / 255, blue: 0x16 / 255)
    static let surface = Color(red: 0x17 / 255, green: 0x1D / 255, blue: 0x27 / 255)
    static let surface2 = Color(red: 0x23 / 255, green: 0x2B / 255, blue: 0x38 / 255)
    static let text = Color(red: 0xF2 / 255, green: 0xF4 / 255, blue: 0xF8 / 255)
    static let muted = Color(red: 0xA5 / 255, green: 0xAF / 255, blue: 0xBE / 255)
    static let accent = Color(red: 0x0A / 255, green: 0x84 / 255, blue: 0xFF / 255)
    static let green = Color(red: 0x30 / 255, green: 0xD1 / 255, blue: 0x58 / 255)
    static let red = Color(red: 0xFF / 255, green: 0x45 / 255, blue: 0x3A / 255)

    static let radius: CGFloat = 14
    static let padding: CGFloat = 16
    static let iconSize: CGFloat = 22
}

/// Card-style grouped container used across settings-like screens.
struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(spacing: 0) { content }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
    }
}

/// Lightweight logger (unified logging). Never log keys, PINs or pairing codes.
enum Log {
    private static let logger = Logger(subsystem: "app.orion.remote", category: "orion")
    static func info(_ s: String) { logger.info("\(s, privacy: .public)") }
    static func warn(_ s: String) { logger.warning("\(s, privacy: .public)") }
    static func error(_ s: String) { logger.error("\(s, privacy: .public)") }
}

enum Haptics {
    static var enabled: Bool { AppSettings.shared.haptics }
    static func tap() { if enabled { UIImpactFeedbackGenerator(style: .light).impactOccurred() } }
    static func click() { if enabled { UIImpactFeedbackGenerator(style: .rigid).impactOccurred(intensity: 0.7) } }
    static func success() { if enabled { UINotificationFeedbackGenerator().notificationOccurred(.success) } }
    static func warning() { if enabled { UINotificationFeedbackGenerator().notificationOccurred(.warning) } }
}
