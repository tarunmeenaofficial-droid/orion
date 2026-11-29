import SwiftUI
import UIKit

/// Precision trackpad surface (UIKit for exact multi-touch handling).
///  • 1 finger move: relative pointer with acceleration   • tap: left click (if Tap to click)
///  • 2-finger tap: right click   • 2-finger move: scroll   • tap then hold+move: drag
final class TrackpadView: UIView, UIGestureRecognizerDelegate {
    private var dragActive = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = UIColor(Theme.surface)
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
        isAccessibilityElement = true
        accessibilityLabel = "Trackpad"
        accessibilityHint = "Slide to move the pointer. Tap to click. Two fingers to scroll."

        let move = UIPanGestureRecognizer(target: self, action: #selector(onMove(_:)))
        move.maximumNumberOfTouches = 1
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(onScroll(_:)))
        scroll.minimumNumberOfTouches = 2
        scroll.maximumNumberOfTouches = 2
        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap))
        let twoTap = UITapGestureRecognizer(target: self, action: #selector(onTwoTap))
        twoTap.numberOfTouchesRequired = 2
        for g in [move, scroll, tap, twoTap] as [UIGestureRecognizer] {
            g.delegate = self
            addGestureRecognizer(g)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func gain(_ velocity: CGPoint) -> Double {
        let speed = hypot(velocity.x, velocity.y)
        let accel = 1 + min(max((Double(speed) - 150) / 700, 0), 2.5)  // gentle when slow, fast when flicked
        return 1.6 * AppSettings.shared.pointerSpeed * accel
    }

    private var lastTapTime: CFTimeInterval = 0

    @objc private func onMove(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            // Tap-and-a-half: a finger that starts moving right after a tap drags (button held).
            if CACurrentMediaTime() - lastTapTime < 0.35 {
                dragActive = true
                InputSender.shared.button(.left, down: true)
                Haptics.tap()
            }
        case .changed:
            let t = g.translation(in: self)
            g.setTranslation(.zero, in: self)
            let k = dragActive ? 1.6 * AppSettings.shared.pointerSpeed : gain(g.velocity(in: self))
            InputSender.shared.moveRelative(dx: Double(t.x) * k, dy: Double(t.y) * k)
        default:
            if dragActive { InputSender.shared.button(.left, down: false) }
            dragActive = false
        }
    }

    @objc private func onScroll(_ g: UIPanGestureRecognizer) {
        guard g.state == .changed else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        InputSender.shared.scroll(dy: Double(t.y) * 5, dx: Double(-t.x) * 5)
    }

    @objc private func onTap() {
        lastTapTime = CACurrentMediaTime()
        if AppSettings.shared.tapToClick { InputSender.shared.click(.left) }
    }
    @objc private func onTwoTap() { InputSender.shared.click(.right) }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith o: UIGestureRecognizer) -> Bool { false }
}

struct TrackpadRepresentable: UIViewRepresentable {
    func makeUIView(context: Context) -> TrackpadView { TrackpadView() }
    func updateUIView(_ v: TrackpadView, context: Context) {}
}

/// Click button that supports press-and-hold (hold Left while moving with another finger = drag).
struct HoldButton: View {
    let title: String
    let icon: String
    let button: MouseButton
    @State private var pressed = false
    init(title: String, icon: String, button: MouseButton) {
        self.title = title
        self.icon = icon
        self.button = button
    }

    var body: some View {
        Label(title, systemImage: icon)
            .font(.headline)
            .frame(maxWidth: .infinity, minHeight: 64)
            .foregroundStyle(Theme.text)
            .background(pressed ? Theme.accent.opacity(0.35) : Theme.surface,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !pressed {
                        pressed = true
                        InputSender.shared.button(button, down: true)
                        Haptics.click()
                    }
                }
                .onEnded { _ in
                    pressed = false
                    InputSender.shared.button(button, down: false)
                })
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { InputSender.shared.click(button) }
    }
}

struct MousepadPanel: View {
    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                TrackpadRepresentable()
                Text("Slide to move the pointer").font(.callout).foregroundStyle(Theme.muted).allowsHitTesting(false)
            }
            .frame(minHeight: 240)
            HStack(spacing: 10) {
                HoldButton(title: "Left click", icon: "computermouse", button: .left)
                HoldButton(title: "Right click", icon: "computermouse.fill", button: .right)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }
}
