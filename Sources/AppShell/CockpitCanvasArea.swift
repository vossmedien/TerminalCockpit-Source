import CockpitProjection
import CompanionAPI
import CoreDomain
import Foundation

/// The history feed's entries of every session, unfiltered; the body applies its project scope.
struct CockpitCanvasHistoryRow: CockpitAreaRow {
    let id = "history"
    let entries: [CompanionSessionHistoryEntry]
}

/// The history feed (replies and reports of every session) as an area of the hub (ADR 0062, TC#88):
/// projected outside any body, only on a changed input and at most once per `minimumInterval`. The web
/// dashboard's live stream reads it (`leitstandEventRows`); the native canvas that showed it is gone.
@MainActor
final class CockpitCanvasArea {
    static let shared = CockpitCanvasArea()
    /// The first change at once, a burst's later ones together (`CockpitPresentationFactsMemo`).
    static let minimumInterval: Duration = .milliseconds(1500)
    /// Inputs neither tracking nor the key see (time windows, plain statics): a read older than this
    /// asks for a projection on a later turn.
    static let historyAge: TimeInterval = 5
    let history = CockpitAreaFeed<CockpitCanvasHistoryRow>()
    private let hub: CockpitProjectionHub
    private let minimumInterval: Duration
    private let now: () -> Date
    private var historyKey: (any Equatable)?
    private var historyProjectedAt: Date?
    /// The last scope window: the entries it was taken from and what it shows.
    private var window: (
        scope: CanvasProjectScope,
        from: [CompanionSessionHistoryEntry],
        shown: [CompanionSessionHistoryEntry],
    )?

    init(
        hub: CockpitProjectionHub? = nil, minimumInterval: Duration = CockpitCanvasArea.minimumInterval,
        now: @escaping () -> Date = Date.init,
    ) {
        self.hub = hub ?? CockpitProjectionAreas.hub
        self.minimumInterval = minimumInterval
        self.now = now
    }

    /// The feed's window for `scope`; `key` carries the untracked inputs (native history revision).
    func history<Key: Equatable>(
        scope: CanvasProjectScope, key: Key, project: @escaping @MainActor () -> CockpitCanvasHistoryRow,
    ) -> [CompanionSessionHistoryEntry] {
        hub.register(.canvasHistory, minimumInterval: minimumInterval) { [weak self] in
            self?.historyProjectedAt = self?.now()
            return [project()]
        }
        history.start(hub, area: .canvasHistory)
        let keyChanged = (historyKey as? Key).map { $0 != key } ?? false
        historyKey = key
        refresh(.canvasHistory, keyChanged: keyChanged, projectedAt: historyProjectedAt, age: Self.historyAge)
        let entries = (history.rows.first ?? project()).entries
        // The same entries keep their buffer: the comparison is an identity check then.
        if let window, window.scope == scope, window.from == entries {
            return window.shown
        }
        let shown = scope.filter(entries: entries)
        window = (scope, entries, shown)
        return shown
    }

    /// Nobody reads the feed any more: the history area stops projecting; the next read subscribes
    /// again and catches up from a snapshot.
    func releaseHistory() {
        history.stop()
    }

    private func refresh(_ area: CockpitArea, keyChanged: Bool, projectedAt: Date?, age: TimeInterval) {
        if keyChanged {
            hub.refresh(area)
        } else if let projectedAt, now().timeIntervalSince(projectedAt) >= age {
            hub.invalidate(area)
        }
    }
}
