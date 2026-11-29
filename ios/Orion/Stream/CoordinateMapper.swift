import CoreGraphics

/// Maps touches on the phone to positions on the streamed Windows desktop.
/// The video is aspect-fit (never stretched/cropped), optionally zoomed and panned.
/// Pure value type so it is unit tested (OrionTests/CoordinateMapperTests).
struct CoordinateMapper: Equatable {
    var viewSize: CGSize
    var videoSize: CGSize
    var zoom: CGFloat = 1
    var pan: CGPoint = .zero  // offset of the zoomed content, in view points

    static let maxZoom: CGFloat = 4

    /// Aspect-fit rectangle at zoom 1 (letterbox/pillarbox margins are outside it).
    var fitRect: CGRect {
        guard viewSize.width > 0, viewSize.height > 0, videoSize.width > 0, videoSize.height > 0 else { return .zero }
        let scale = min(viewSize.width / videoSize.width, viewSize.height / videoSize.height)
        let w = videoSize.width * scale, h = videoSize.height * scale
        return CGRect(x: (viewSize.width - w) / 2, y: (viewSize.height - h) / 2, width: w, height: h)
    }

    /// Where the video is drawn after zoom and pan.
    var contentRect: CGRect {
        let f = fitRect
        let w = f.width * zoom, h = f.height * zoom
        return CGRect(x: f.midX - w / 2 + pan.x, y: f.midY - h / 2 + pan.y, width: w, height: h)
    }

    /// Normalized desktop position (0...1) or nil when the touch is in the black margins.
    func normalized(_ p: CGPoint) -> CGPoint? {
        let r = contentRect
        guard r.width > 0, r.height > 0, r.contains(p) else { return nil }
        return CGPoint(x: (p.x - r.minX) / r.width, y: (p.y - r.minY) / r.height)
    }

    /// Zooms around an anchor point in view coordinates, keeping the content under it fixed.
    mutating func zoomBy(_ factor: CGFloat, anchor: CGPoint) {
        let old = contentRect
        let newZoom = min(max(zoom * factor, 1), CoordinateMapper.maxZoom)
        guard old.width > 0 else { return }
        let rel = CGPoint(x: (anchor.x - old.minX) / old.width, y: (anchor.y - old.minY) / old.height)
        zoom = newZoom
        let f = fitRect
        let w = f.width * zoom, h = f.height * zoom
        // Solve for pan so that anchor stays over the same content point.
        pan = CGPoint(x: anchor.x - rel.x * w - (f.midX - w / 2), y: anchor.y - rel.y * h - (f.midY - h / 2))
        clampPan()
    }

    mutating func panBy(_ d: CGPoint) {
        pan.x += d.x
        pan.y += d.y
        clampPan()
    }

    /// Keeps the zoomed content covering the fit area (no empty gaps when zoomed in).
    mutating func clampPan() {
        if zoom <= 1 {
            zoom = 1
            pan = .zero
            return
        }
        let f = fitRect
        let maxX = (f.width * zoom - f.width) / 2, maxY = (f.height * zoom - f.height) / 2
        pan.x = min(max(pan.x, -maxX), maxX)
        pan.y = min(max(pan.y, -maxY), maxY)
    }
}
