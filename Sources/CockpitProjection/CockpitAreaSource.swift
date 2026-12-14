import Foundation

/// The producing side of one area: the published rows, their sequence and a bounded journal of
/// deltas for a subscriber that resumes (ADR 0062 points 2 and 3). Pure value logic.
public struct CockpitAreaSource<Row: CockpitAreaRow>: Sendable {
    /// T3 replays at most 128 events or 1 MiB; these areas are small, so 64 deltas suffice and a
    /// snapshot is cheap beyond them.
    public static var journalLimit: Int {
        64
    }

    public let area: CockpitArea
    public private(set) var epoch: UUID
    public private(set) var sequence: UInt64 = 0
    public private(set) var rows: [Row] = []
    /// The rows came from the archive and no projection of this run has confirmed them yet.
    public private(set) var restored = false
    private var journal: [CockpitAreaDelta<Row>] = []

    public init(area: CockpitArea, epoch: UUID = UUID()) {
        self.area = area
        self.epoch = epoch
    }

    /// Continues the archived snapshot: same epoch and sequence, so the first projection of this run
    /// goes out as a delta against what the subscribers already show.
    public init(restoring snapshot: CockpitAreaSnapshot<Row>) {
        area = snapshot.area
        epoch = snapshot.epoch
        sequence = snapshot.sequence
        rows = Self.unique(snapshot.rows)
        restored = true
    }

    public var snapshot: CockpitAreaSnapshot<Row> {
        .init(area: area, epoch: epoch, sequence: sequence, rows: rows, restored: restored)
    }

    /// Publishes a projection; a row whose identity appeared earlier in the list is dropped. Nil when
    /// the rows equal the published ones: no delta and no new sequence.
    @discardableResult
    public mutating func publish(_ projected: [Row]) -> CockpitAreaDelta<Row>? {
        restored = false
        let next = Self.unique(projected)
        guard let delta = CockpitAreaDelta.between(rows, next, area: area, epoch: epoch, base: sequence) else {
            return nil
        }
        rows = next
        sequence = delta.sequence
        journal.append(delta)
        if journal.count > Self.journalLimit {
            journal.removeFirst(journal.count - Self.journalLimit)
        }
        return delta
    }

    /// What a subscriber standing at `epoch`/`sequence` needs: the journaled deltas after it, or a
    /// snapshot when they are gone, the epoch is another one or the subscriber is ahead.
    public func resume(epoch: UUID?, after sequence: UInt64?) -> [CockpitAreaEvent<Row>] {
        guard let epoch, let sequence, epoch == self.epoch, sequence <= self.sequence else {
            return [.snapshot(snapshot)]
        }
        let missing = journal.filter { $0.base >= sequence }
        guard missing.count == Int(self.sequence - sequence), missing.first?.base ?? sequence == sequence else {
            return [.snapshot(snapshot)]
        }
        return missing.map { .delta($0) }
    }

    private static func unique(_ rows: [Row]) -> [Row] {
        var seen = Set<Row.ID>()
        return rows.filter { seen.insert($0.id).inserted }
    }
}

/// The consuming side: applies a snapshot or the delta that follows its own sequence. A delta of
/// another epoch or base is a gap; the replica keeps its state and the caller fetches a snapshot,
/// so it never shows a state a delta is missing from (ADR 0062 point 3).
public struct CockpitAreaReplica<Row: CockpitAreaRow>: Sendable {
    public enum Outcome: Equatable, Sendable {
        case applied
        case gap
    }

    public private(set) var epoch: UUID?
    public private(set) var sequence: UInt64?
    public private(set) var rows: [Row] = []
    public private(set) var restored = false

    public init() {}

    @discardableResult
    public mutating func apply(_ event: CockpitAreaEvent<Row>) -> Outcome {
        switch event {
        case let .snapshot(snapshot):
            epoch = snapshot.epoch
            sequence = snapshot.sequence
            rows = snapshot.rows
            restored = snapshot.restored
            return .applied
        case let .delta(delta):
            return apply(delta)
        }
    }

    private mutating func apply(_ delta: CockpitAreaDelta<Row>) -> Outcome {
        guard let epoch, let sequence, delta.epoch == epoch, delta.base == sequence else { return .gap }
        var values = Dictionary(rows.map { ($0.id, $0) }) { first, _ in first }
        for id in delta.removed {
            values[id] = nil
        }
        for row in delta.upserted {
            values[row.id] = row
        }
        let order = delta.order ?? rows.map(\.id)
        let next = order.compactMap { values[$0] }
        // A row without a place, or a place without a row, is a delta this replica cannot follow.
        guard next.count == order.count, next.count == values.count else { return .gap }
        rows = next
        self.sequence = delta.sequence
        restored = false
        return .applied
    }
}
