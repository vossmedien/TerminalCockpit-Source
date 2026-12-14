import CockpitProjection
import CoreDomain
import Foundation

/// One fact of the sidebar area (ADR 0062): a session's completed task or a finished project.
struct CockpitSidebarRow: CockpitAreaRow, Codable {
    enum Key: Hashable, Codable, Sendable {
        case completed(SessionID)
        case finished(ProjectID)
    }

    let id: Key
    var task: OrchestrationTask?

    /// Completed tasks, then finished projects, each ordered by identity.
    static func rows(_ facts: CockpitRootFacts) -> [Self] {
        let completed = facts.completed
            .map { ($0.key.rawValue.uuidString, Self(id: .completed($0.key), task: $0.value)) }
        let finished = facts.finished.map { ($0.rawValue.uuidString, Self(id: .finished($0))) }
        return (completed.sorted { $0.0 < $1.0 } + finished.sorted { $0.0 < $1.0 }).map(\.1)
    }

    /// The facts the rows were made from: `facts(rows(x)) == x`.
    static func facts(_ rows: [Self]) -> CockpitRootFacts {
        var completed: [SessionID: OrchestrationTask] = [:]
        var finished = Set<ProjectID>()
        for row in rows {
            switch row.id {
            case let .completed(session): completed[session] = row.task
            case let .finished(project): finished.insert(project)
            }
        }
        return .init(completed: completed, finished: finished)
    }
}

extension CockpitRootView {
    /// The sidebar's facts from its area instead of a projection in the body. The projection reads
    /// the session facts and the orchestration state (observed), the root's view state comes as the
    /// key, and a change of the tiles' facts invalidates it as well (`tilesChanged`). The first change
    /// projects at once, later ones at most every 1.5 s, as the memo did (ADR 0046).
    func sidebarAreaFacts(_ feed: CockpitAreaFeed<CockpitSidebarRow>) -> CockpitRootFacts {
        CockpitProjectionAreas.attach(
            .sidebar, key: presentationMemoKey, archive: .rows, minimumInterval: .milliseconds(1500),
        ) { [self] in
            CockpitSidebarRow.rows(rootFacts())
        }
        feed.start(CockpitProjectionAreas.hub, area: .sidebar)
        return CockpitSidebarRow.facts(feed.rows)
    }
}
