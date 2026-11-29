import SwiftUI
import UIKit

/// The live desktop. One instance (and one display layer) is shared by the landscape viewer and
/// the portrait preview, so switching modes never restarts the stream.
final class StreamView: UIView, UIGestureRecognizerDelegate {
    static let shared = StreamView()

    private let videoLayer = StreamEngine.shared.video.layer
    private(set) var mapper = CoordinateMapper(viewSize: .zero, videoSize: CGSize(width: 1920, height: 1080))
    /// Direct touch control (Touch mode or portrait preview taps).
    var touchInputEnabled = true

    private var dragging = false
    private var longPressStart: CGPoint = .zero
    private var pinching = false

    private init() {
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(videoLayer)
        isMultipleTouchEnabled = true
        isAccessibilityElement = true
        accessibilityLabel = "Windows desktop"
        accessibilityHint = "Tap to click. Touch and hold for right click; hold then drag to drag."

        let tap = UITapGestureRecognizer(target: self, action: #selector(onTap(_:)))
        let twoTap = UITapGestureRecognizer(target: self, action: #selector(onTwoFingerTap(_:)))
        twoTap.numberOfTouchesRequired = 2
        let long = UILongPressGestureRecognizer(target: self, action: #selector(onLongPress(_:)))
        long.minimumPressDuration = 0.45
        long.allowableMovement = 10
        let pan = UIPanGestureRecognizer(target: self, action: #selector(onPan(_:)))
        pan.maximumNumberOfTouches = 1
        let twoPan = UIPanGestureRecognizer(target: self, action: #selector(onTwoFingerPan(_:)))
        twoPan.minimumNumberOfTouches = 2
        twoPan.maximumNumberOfTouches = 2
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(onPinch(_:)))
        pan.require(toFail: long)  // deterministic: quick drag = hover, hold-then-drag = drag
        for g in [tap, twoTap, long, pan, twoPan, pinch] as [UIGestureRecognizer] {
            g.delegate = self
            addGestureRecognizer(g)
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        mapper.viewSize = bounds.size
        mapper.videoSize = StreamEngine.shared.video.videoSize
        mapper.clampPan()
        applyLayerFrame()
    }

    private func applyLayerFrame() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.frame = mapper.contentRect
        CATransaction.commit()
    }

    func resetZoom() {
        mapper.zoom = 1
        mapper.pan = .zero
        applyLayerFrame()
    }

    private var refSize: (Int, Int) {
        let s = StreamEngine.shared.video.videoSize
        return (Int(s.width), Int(s.height))
    }

    private func pointTo(_ p: CGPoint) -> Bool {
        guard let n = mapper.normalized(p) else { return false }  // margins are ignored
        let (w, h) = refSize
        InputSender.shared.moveAbsolute(nx: n.x, ny: n.y, refWidth: w, refHeight: h)
        return true
    }

    // MARK: Gestures (Touch mode)

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Pinch and two-finger pan may run together; pinch wins for zoom, see onTwoFingerPan.
        (g is UIPinchGestureRecognizer && other is UIPanGestureRecognizer) || (g is UIPanGestureRecognizer && other is UIPinchGestureRecognizer)
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { touchInputEnabled }

    @objc private func onTap(_ g: UITapGestureRecognizer) {
        // Every tap is a click; Windows itself turns two quick taps into a double-click,
        // so single clicks are never delayed waiting for a possible second tap.
        if pointTo(g.location(in: self)) { InputSender.shared.click(.left) }
    }

    @objc private func onTwoFingerTap(_ g: UITapGestureRecognizer) {
        if pointTo(g.location(in: self)) { InputSender.shared.click(.right) }
    }

    @objc private func onLongPress(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: self)
        switch g.state {
        case .began:
            longPressStart = p
            dragging = false
            Haptics.tap()
        case .changed:
            if !dragging, hypot(p.x - longPressStart.x, p.y - longPressStart.y) > 8 {
                dragging = pointTo(longPressStart)
                if dragging { InputSender.shared.button(.left, down: true) }
            }
            if dragging { _ = pointTo(p) }
        case .ended:
            if dragging {
                _ = pointTo(p)
                InputSender.shared.button(.left, down: false)
            } else if pointTo(longPressStart) {
                InputSender.shared.click(.right)
            }
            dragging = false
        case .cancelled, .failed:
            if dragging { InputSender.shared.button(.left, down: false) }
            dragging = false
        default: break
        }
    }

    @objc private func onPan(_ g: UIPanGestureRecognizer) {
        if g.state == .began || g.state == .changed { _ = pointTo(g.location(in: self)) }  // hover
    }

    @objc private func onTwoFingerPan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        if pinching { return }
        if mapper.zoom > 1 {
            mapper.panBy(t)
            applyLayerFrame()
        } else {
            // 120 = one wheel notch; ~1 notch per 24 pt of finger travel, natural direction.
            InputSender.shared.scroll(dy: Double(t.y) * 5, dx: Double(-t.x) * 5)
        }
    }

    @objc private func onPinch(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began: pinching = true
        case .changed:
            mapper.zoomBy(g.scale, anchor: g.location(in: self))
            g.scale = 1
            applyLayerFrame()
        default:
            pinching = false
        }
    }
}

/// SwiftUI host for the shared StreamView. Re-parents the single view instead of creating a new one.
/// During a mode switch SwiftUI briefly keeps the old host alive next to the new one; only the newest
/// host owns the view, so the two never fight over it (which left the picture in the hidden copy).
struct StreamViewHost: UIViewRepresentable {
    var touchInput: Bool

    final class Coordinator {}
    private static weak var owner: Coordinator?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        StreamViewHost.owner = context.coordinator
        attach(to: container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        guard StreamViewHost.owner === context.coordinator else { return }
        StreamView.shared.touchInputEnabled = touchInput
        if StreamView.shared.superview !== container { attach(to: container) }
    }

    static func dismantleUIView(_ container: UIView, coordinator: Coordinator) {
        if StreamView.shared.superview === container, owner === coordinator { StreamView.shared.removeFromSuperview() }
    }

    private func attach(to container: UIView) {
        let v = StreamView.shared
        v.removeFromSuperview()
        v.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(v)
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            v.topAnchor.constraint(equalTo: container.topAnchor),
            v.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        v.touchInputEnabled = touchInput
    }
}
