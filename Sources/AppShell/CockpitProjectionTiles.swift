import CockpitProjection
import CoreDomain
import Foundation

/// One session's slice of `CockpitSessionPresentationFacts` as a row of the tiles area (ADR 0062).
struct CockpitTileRow: CockpitAreaRow {
    let id: SessionID
    var status: SessionStatus?
    var signals: SessionStatus.Signals?
    var background: SessionBackgroundWork?
    var subagents: SessionSubagentSummary?

    /// One row per session in any of the facts' tables, ordered by identity so an unchanged set keeps
    /// its order.
    static func rows(_ facts: CockpitSessionPresentationFacts) -> [Self] {
        let ids = Set(facts.statuses.keys).union(facts.signals.keys).union(facts.background.keys)
            .union(facts.subagents.keys)
        return ids.map { ($0.rawValue.uuidString, $0) }.sorted { $0.0 < $1.0 }.map { _, id in
            Self(
                id: id, status: facts.statuses[id], signals: facts.signals[id], background: facts.background[id],
                subagents: facts.subagents[id],
            )
        }
    }

    /// The facts the rows were made from: `facts(rows(x)) == x`.
    static func facts(_ rows: [Self]) -> CockpitSessionPresentationFacts {
        var statuses: [SessionID: SessionStatus] = [:]
        var signals: [SessionID: SessionStatus.Signals] = [:]
        var background: [SessionID: SessionBackgroundWork] = [:]
        var subagents: [SessionID: SessionSubagentSummary] = [:]
        for row in rows {
            statuses[row.id] = row.status
            signals[row.id] = row.signals
            background[row.id] = row.background
            subagents[row.id] = row.subagents
        }
        return .init(statuses: statuses, background: background, subagents: subagents, signals: signals)
    }

    /// The tiles keep only the status over a restart; signals, background work and subagents come
    /// with the first projection.
    static let archive = CockpitAreaArchive<Self>.records(record(of:), row: row(of:))

    private static func record(of row: Self) -> CockpitTileRecord? {
        row.status.flatMap { CockpitTileRecord(id: row.id, status: $0) }
    }

    private static func row(of record: CockpitTileRecord) -> Self? {
        record.status.map { Self(id: record.id, status: $0) }
    }
}

/// The tiles area. While it is subscribed, the regions hand their subtree these rows instead of the
/// shared ones: they follow the facts store for its triggers (tracked change, window boundary,
/// untracked inputs, view state, TC#79), but every read goes through the hub, which projects only
/// with a visible window and delivers a delta. Hidden, a read projects nothing and the rows keep
/// what they show. Acting gates read the store, never these rows.
@MainActor
final class CockpitProjectionTiles {
    static let shared = CockpitProjectionTiles()

    let rows: CockpitSessionRows
    private let hub: CockpitProjectionHub
    private var replica = CockpitAreaReplica<CockpitTileRow>()
    private var facts: CockpitSessionPresentationFacts?
    private var subscription: CockpitAreaSubscription?

    init(hub: CockpitProjectionHub = CockpitProjectionAreas.hub, rows: CockpitSessionRows = CockpitSessionRows()) {
        self.hub = hub
        self.rows = rows
    }

    var isSubscribed: Bool {
        subscription != nil
    }

    /// The rows for a region body of `root`; subscribes on the first call after `release`.
    func lookup(for root: CockpitRootView) -> CockpitSessionRowLookup {
        hub.register(.tiles, archive: CockpitTileRow.archive, tracksInputs: false) {
            CockpitTileRow.rows(root.sessionPresentationFacts())
        }
        if subscription == nil {
            subscription = hub.subscribe(.tiles, as: CockpitTileRow.self) { [weak self] events in
                self?.receive(events)
            }
        }
        let view = CockpitSessionRows.ViewState(
            windowID: root.currentWindowID, goalRevision: root.sessionGoalUIRevision, tiles: root.workspaceTiles,
        )
        rows.follow(.shared, view: view) { [weak self] in
            self?.read() ?? root.sessionPresentationFacts()
        }
        return .rows(rows)
    }

    /// The workspace region left the screen: the area has no subscriber from here.
    func release() {
        subscription?.cancel()
        subscription = nil
    }

    /// The rows' read: projects when demanded (its delta arrives in `receive` first), otherwise
    /// answers with what the rows already show.
    func read() -> CockpitSessionPresentationFacts {
        hub.refresh(.tiles)
        return facts ?? .init(statuses: [:], background: [:], subagents: [:], signals: [:])
    }

    private func receive(_ events: [CockpitAreaEvent<CockpitTileRow>]) {
        for event in events {
            guard replica.apply(event) == .applied else {
                // The snapshot arrives through `receive` again, before `resync` returns.
                subscription?.resync()
                return
            }
        }
        let next = CockpitTileRow.facts(replica.rows)
        guard next != facts else { return }
        facts = next
        rows.submit(next)
        CockpitProjectionAreas.tilesChanged()
    }
}

/// The status of one tile as the archive keeps it.
struct CockpitTileRecord: Codable, Sendable {
    let id: SessionID
    let kind: String
    var count: Int?
    var origin: CockpitStopOrigin?

    private static let plain: [String: SessionStatus] = [
        "working": .working, "checking": .checking, "unavailable": .unavailable, "waiting": .waiting,
        "limited": .limited, "blocked": .blocked, "outOfCredit": .outOfCredit, "paused": .paused,
        "ready": .ready, "done": .done, "stopped": .stopped, "sleeping": .sleeping,
        "resourceWaiting": .resourceWaiting, "resourceUnknown": .resourceUnknown, "failed": .failed,
    ]

    init?(id: SessionID, status: SessionStatus) {
        self.id = id
        switch status {
        case let .subagents(count): kind = "subagents"; self.count = count
        case let .background(count): kind = "background"; self.count = count
        case let .scopeStopped(origin): kind = "scopeStopped"; self.origin = origin
        default:
            guard let name = Self.plain.first(where: { $0.value == status })?.key else { return nil }
            kind = name
        }
    }

    var status: SessionStatus? {
        if let status = Self.plain[kind] {
            return status
        }
        switch kind {
        case "subagents": return count.map(SessionStatus.subagents)
        case "background": return count.map(SessionStatus.background)
        case "scopeStopped": return .scopeStopped(origin)
        default: return nil
        }
    }
}
