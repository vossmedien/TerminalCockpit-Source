import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ReleaseChannelFeature
import SwiftUI

/// Native direct children of one managed session, as last observed by the orchestration runtime.
/// Only sessions selected for orchestration have a verified child catalog; all others stay absent.
struct SessionSubagentSummary: Equatable {
    var sessionID: SessionID?
    let items: [OrchestrationSubagentSnapshot]
    let hasMore: Bool
    let isFresh: Bool
    let capturedAt: Date

    var activeCount: Int {
        items.count(where: { $0.status == "active" })
    }

    var countTitle: String {
        hasMore ? "\(items.count)+" : "\(items.count)"
    }

    static func index(_ tasks: [OrchestrationTask]) -> [SessionID: SessionSubagentSummary] {
        var result: [SessionID: SessionSubagentSummary] = [:]
        for task in tasks where !task.isArchived {
            guard let sessionID = task.responsibleSession?.sessionID,
                  let collection = task.snapshot.subagents
            else { continue }
            result[sessionID] = .init(
                sessionID: sessionID,
                items: collection.items, hasMore: collection.hasMore,
                isFresh: task.snapshot.isFresh, capturedAt: task.snapshot.capturedAt,
            )
        }
        return result
    }
}

/// A session's native children, read from its own row (TC#79): the environment value stays equal
/// while the rows change, so only the reader of the changed session updates.
struct SessionSubagentLookup: Equatable {
    var rows: CockpitSessionRowLookup = .empty

    @MainActor subscript(id: SessionID) -> SessionSubagentSummary? {
        rows.subagents(id)
    }
}

/// A session's shells, monitors, subagents and workflow runs, read from its own row (TC#79).
struct SessionBackgroundWorkLookup: Equatable {
    var rows: CockpitSessionRowLookup = .empty

    init(rows: CockpitSessionRowLookup = .empty) {
        self.rows = rows
    }

    /// A fixed value, for previews and tests.
    init(_ work: [SessionID: SessionBackgroundWork]) {
        rows = .facts(.init(statuses: [:], background: work, subagents: [:], signals: [:]))
    }

    @MainActor subscript(id: SessionID) -> SessionBackgroundWork? {
        rows.background(id)
    }

    /// "Kind: label" of what runs now, without event times: changes only when work starts or ends.
    @MainActor func runningLabels(_ id: SessionID) -> [String] {
        rows.runningLabels(id)
    }
}

extension EnvironmentValues {
    @Entry var sessionSubagents = SessionSubagentLookup()
    /// Shells, monitors, subagents and workflow runs of every session, running or just ended.
    @Entry var sessionBackgroundWork = SessionBackgroundWorkLookup()
    @Entry var orchestrationController: OrchestrationController?
    @Entry var subagentViewer: SubagentViewerPresenter?
}

extension OrchestrationController {
    /// Only a Codex coordinator thread can be opened as an interactive terminal.
    var codexCoordinatorThreadID: String? {
        guard state.settings.modelStrategy.selection?.effectiveProvider != .claudeCode else { return nil }
        return state.settings.orchestratorThreadID
    }

    var sessionSubagentIndex: [SessionID: SessionSubagentSummary] {
        SessionSubagentSummary.index(state.tasks)
    }
}
