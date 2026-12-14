import CoreGraphics

/// The task bar's measures (`CanvasChecklistBar`): one segment per task.
enum CanvasCardGeometry {
    static let barHeight: CGFloat = 5

    /// One task's segment of a bar; long lists get thinner gaps so every task keeps its own segment.
    static func segment(_ index: Int, of count: Int, in bar: CGRect) -> CGRect {
        guard count > 0 else { return .zero }
        let gap = min(3, bar.width / CGFloat(3 * count))
        let width = (bar.width - gap * CGFloat(count - 1)) / CGFloat(count)
        return CGRect(x: bar.minX + CGFloat(index) * (width + gap), y: bar.minY, width: width, height: bar.height)
    }
}
