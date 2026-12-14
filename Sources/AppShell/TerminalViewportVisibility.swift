import CoreGraphics

enum TerminalViewportVisibility {
    /// Where a frame lies relative to the scroll viewport, with half a viewport of runway above
    /// and below. The grid builds slot content within the runway; a live terminal attaches when
    /// visible and detaches only beyond the runway, so scrolling across a viewport edge does not
    /// rebuild its Metal renderer and replay its output on every crossing.
    enum Proximity: Equatable {
        case visible
        case near
        case far
    }

    static func isVisible(frame: CGRect, viewportSize: CGSize) -> Bool {
        guard frame.width > 0,
              frame.height > 0,
              viewportSize.width > 0,
              viewportSize.height > 0
        else { return false }
        let viewport = CGRect(origin: .zero, size: viewportSize)
        let intersection = frame.intersection(viewport)
        return !intersection.isNull && intersection.width >= 1 && intersection.height >= 1
    }

    static func isNear(frame: CGRect, viewportSize: CGSize) -> Bool {
        let runway = max(0, viewportSize.height / 2)
        return isVisible(
            frame: frame.offsetBy(dx: 0, dy: runway),
            viewportSize: CGSize(width: viewportSize.width, height: viewportSize.height + runway * 2),
        )
    }

    static func proximity(frame: CGRect, viewportSize: CGSize) -> Proximity {
        if isVisible(frame: frame, viewportSize: viewportSize) {
            return .visible
        }
        return isNear(frame: frame, viewportSize: viewportSize) ? .near : .far
    }
}
