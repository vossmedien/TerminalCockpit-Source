import CoreDomain
import CoreGraphics
import Foundation

/// An occupied tile, the last tile before a row's vacant trailing space, or the grid's last tile
/// when the pointer is in the free row below the grid.
struct SessionTileDropSlot: Equatable {
    let target: SessionID
    var fillsVacancy = false
    var opensRow = false
}

/// A step through the grid's order from the tile menu or the keyboard.
enum SessionTileMoveStep: CaseIterable {
    case first
    case earlier
    case later
    case last
}

/// Moving tiles within the grid's order, independent of any view.
enum SessionTileMove {
    /// A gutter belongs to the nearest tile beside it; usable trailing space belongs to that row's
    /// last tile, and one row's height below the grid opens a new last row. Releasing on the dragged
    /// tile's own place or outside the grid cancels. (Gutters used to cancel: a release between two
    /// tiles silently did nothing.)
    static func slot(
        at point: CGPoint, frames: [SessionID: CGRect], source: SessionID,
        width: CGFloat? = nil, spacing: CGFloat = 12,
        minimumWidth: CGFloat = SessionTileLayout.minimumWidth,
    ) -> SessionTileDropSlot? {
        // The dragged source's measured frame moves over the pointer and destination.
        // It must remain visible, but only other tiles participate in the target hit test.
        guard frames[source] != nil else { return nil }
        if let target = frames.first(where: { $0.key != source && $0.value.contains(point) })?.key {
            return SessionTileDropSlot(target: target)
        }
        // Only inside the grid: a point beyond its left, top or right edge still cancels.
        if point.x >= 0, point.y >= 0, width.map({ point.x <= $0 }) ?? true, let near = frames.filter({
            $0.key != source && $0.value.insetBy(dx: -spacing, dy: -spacing).contains(point)
        }).min(by: { distance(point, $0.value) < distance(point, $1.value) })?.key {
            return SessionTileDropSlot(target: near)
        }
        guard let width, point.x >= 0, point.x <= width else { return nil }
        if let last = frames.filter({ point.y >= $0.value.minY && point.y < $0.value.maxY })
            .max(by: { $0.value.maxX < $1.value.maxX }) {
            guard last.key != source, point.x >= last.value.maxX + spacing,
                  width - last.value.maxX - spacing >= minimumWidth else { return nil }
            return SessionTileDropSlot(target: last.key, fillsVacancy: true)
        }
        guard let bottom = frames.values.map(\.maxY).max(),
              let anchor = frames.filter({ $0.key != source })
              .max(by: { ($0.value.maxY, $0.value.maxX) < ($1.value.maxY, $1.value.maxX) }),
              point.y >= bottom + spacing, point.y <= bottom + spacing + anchor.value.height
        else { return nil }
        return SessionTileDropSlot(target: anchor.key, opensRow: true)
    }

    private static func distance(_ point: CGPoint, _ rect: CGRect) -> CGFloat {
        hypot(max(rect.minX - point.x, 0, point.x - rect.maxX), max(rect.minY - point.y, 0, point.y - rect.maxY))
    }

    /// Explicit exchange: every other session keeps its place and identity.
    static func order(_ order: [SessionID], moving source: SessionID, to slot: SessionTileDropSlot) -> [SessionID] {
        guard source != slot.target, let sourceIndex = order.firstIndex(of: source),
              let targetIndex = order.firstIndex(of: slot.target)
        else { return order }
        var result = order
        result.swapAt(sourceIndex, targetIndex)
        return result
    }

    static func order(_ order: [SessionID], moving source: SessionID, by step: SessionTileMoveStep) -> [SessionID] {
        guard let index = order.firstIndex(of: source) else { return order }
        let destination = switch step {
        case .first: 0
        case .earlier: max(0, index - 1)
        case .later: min(order.count - 1, index + 1)
        case .last: order.count - 1
        }
        var result = order
        result.remove(at: index)
        result.insert(source, at: destination)
        return result
    }

    static func canMove(_ order: [SessionID], _ source: SessionID, by step: SessionTileMoveStep) -> Bool {
        Self.order(order, moving: source, by: step) != order
    }

    /// Steps count only the tiles the grid shows; minimized sessions keep their places, so every
    /// enabled step changes what the user sees.
    static func order(
        _ order: [SessionID], visible: [SessionID], moving source: SessionID, by step: SessionTileMoveStep,
    ) -> [SessionID] {
        merging(Self.order(visible, moving: source, by: step), into: order)
    }

    /// Sizes stay with their places: a step moves sessions through the grid's existing slots, so
    /// row ends and widths from earlier drags or resizes keep the grid's shape.
    static func sizes(
        after step: SessionTileMoveStep, of source: SessionID, visible: [SessionID],
        preferences: [SessionTileLayoutPreference],
    ) -> [UUID: SessionTileLayoutPreference] {
        guard visible.count == preferences.count else { return [:] }
        let moved = Self.order(visible, moving: source, by: step)
        return Dictionary(zip(moved.map(\.rawValue), preferences)) { first, _ in first }
    }
}

extension SessionTileMoveStep {
    var title: String {
        switch self {
        case .first: String(localized: "An den Anfang", bundle: .main)
        case .earlier: String(localized: "Nach vorne", bundle: .main)
        case .later: String(localized: "Nach hinten", bundle: .main)
        case .last: String(localized: "Ans Ende", bundle: .main)
        }
    }

    var symbol: String {
        switch self {
        case .first: "arrow.left.to.line"
        case .earlier: "arrow.left"
        case .later: "arrow.right"
        case .last: "arrow.right.to.line"
        }
    }
}

extension SessionTileMove {
    /// Hidden/minimized sessions retain their positions while the visible subsequence moves.
    static func merging(_ moved: [SessionID], into order: [SessionID]) -> [SessionID] {
        let visible = Set(moved)
        var iterator = moved.makeIterator()
        return order.map { visible.contains($0) ? iterator.next() ?? $0 : $0 }
    }
}
