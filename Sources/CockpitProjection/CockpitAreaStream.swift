import Foundation

/// The areas of the surface that subscribe to finished states instead of computing them (ADR 0062).
public enum CockpitArea: String, CaseIterable, Codable, Sendable {
    /// Completed task per session and finished projects.
    case sidebar
    /// Status, signals, background work and subagents per session: what tiles, rows and cards read.
    case tiles
    /// The inbox's completions in the toolbar.
    case inbox
    /// The overview: cards of running visible sessions, open questions, the launch hold.
    case situation
    /// The canvas board: every visible session's card, links, events and Jev (TC#88).
    case canvas
    /// The canvas history feed: mirrored replies and reports of every session (TC#88).
    case canvasHistory
}

/// One row of an area: a stable identity and a value that is compared before it goes out.
public protocol CockpitAreaRow: Identifiable, Equatable, Sendable where ID: Sendable {}

/// Every row of an area at one sequence. A new epoch starts with every new source; a subscriber of
/// another epoch gets a snapshot, never a delta.
public struct CockpitAreaSnapshot<Row: CockpitAreaRow>: Equatable, Sendable {
    public let area: CockpitArea
    public let epoch: UUID
    public let sequence: UInt64
    public let rows: [Row]
    /// Read back from the archive at launch and not computed in this run yet: display only.
    public let restored: Bool

    public init(area: CockpitArea, epoch: UUID, sequence: UInt64, rows: [Row], restored: Bool = false) {
        self.area = area
        self.epoch = epoch
        self.sequence = sequence
        self.rows = rows
        self.restored = restored
    }
}

/// The change from `base` to `base + 1`: new or changed rows, removed identities and the whole
/// order only when it changed.
public struct CockpitAreaDelta<Row: CockpitAreaRow>: Equatable, Sendable {
    public let area: CockpitArea
    public let epoch: UUID
    public let base: UInt64
    public let upserted: [Row]
    public let removed: [Row.ID]
    public let order: [Row.ID]?

    public var sequence: UInt64 {
        base + 1
    }

    public init(
        area: CockpitArea, epoch: UUID, base: UInt64, upserted: [Row], removed: [Row.ID], order: [Row.ID]?,
    ) {
        self.area = area
        self.epoch = epoch
        self.base = base
        self.upserted = upserted
        self.removed = removed
        self.order = order
    }

    /// The delta from `old` to `new`; nil when nothing changed (ADR 0046).
    static func between(
        _ old: [Row], _ new: [Row], area: CockpitArea, epoch: UUID, base: UInt64,
    ) -> Self? {
        var previous = Dictionary(old.map { ($0.id, $0) }) { first, _ in first }
        var upserted: [Row] = []
        for row in new where previous.removeValue(forKey: row.id) != row {
            upserted.append(row)
        }
        let removed = old.map(\.id).filter { previous[$0] != nil }
        let newOrder = new.map(\.id)
        let order = old.map(\.id) == newOrder ? nil : newOrder
        guard !upserted.isEmpty || !removed.isEmpty || order != nil else { return nil }
        return .init(area: area, epoch: epoch, base: base, upserted: upserted, removed: removed, order: order)
    }
}

/// What a subscriber receives.
public enum CockpitAreaEvent<Row: CockpitAreaRow>: Equatable, Sendable {
    case snapshot(CockpitAreaSnapshot<Row>)
    case delta(CockpitAreaDelta<Row>)

    public var sequence: UInt64 {
        switch self {
        case let .snapshot(snapshot): snapshot.sequence
        case let .delta(delta): delta.sequence
        }
    }
}
