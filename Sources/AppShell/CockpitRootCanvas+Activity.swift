import AutomationDomain
import BoardFeature
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// Rendering consumes retained decision state; it never consults a model or the keychain.
    var canvasJevProjection: CanvasJevProjection {
        let jev = CockpitJev.shared
        return .project(.init(
            settings: jev.settings,
            projects: Set(workspaceSessions.map(\.project)).union(jev.knownProjects),
            isConfigured: jev.isAvailable, hasKey: jev.hasKey, failure: jev.failure,
            hasLoadedHistory: jev.hasLoadedHistory, records: jev.recent, observedAt: Date(),
            keyRejected: jev.keyRejected,
        ))
    }

    /// Preserve the original event identity and exact live source; ignored notices stay quiet.
    var canvasBubbleCandidates: [CanvasInboxBubbleCandidate]? {
        guard let automation else { return nil }
        let items = automation.inboxProjection.mirroredItems.prefix(200)
        guard !items.isEmpty else { return [] }
        let needed = Set(items.compactMap(\.event.source.sessionID))
        var sessions: [SessionID: WorkspaceSession] = [:]
        sessions.reserveCapacity(needed.count)
        for session in workspaceSessions where needed.contains(session.id) && sessions[session.id] == nil {
            sessions[session.id] = session
        }
        let now = Date()
        return items.compactMap { item in
            let event = item.event
            let source = event.source
            guard !item.disposition.suppressesAttention(at: now),
                  let id = source.sessionID, let session = sessions[id],
                  source.projectID == nil || source.projectID == session.projectID,
                  source.accountID == nil || source.accountID == session.accountID,
                  source.threadID == nil || source.threadID == session.threadID else { return nil }
            return .init(
                id: event.id, projectID: source.projectID, sessionID: id,
                createdAt: event.createdAt, title: event.title, preview: event.body, updatedAt: event.updatedAt,
                kind: event.kind.rawValue, isSettled: [.resolved, .superseded].contains(event.status),
            )
        }
    }

    /// Lead, coordinator, worker or plain session, from state the Cockpit keeps (leads, worker links).
    func situationRole(_ session: WorkspaceSession, isWorker: Bool) -> BoardSessionRole {
        let settings = orchestration?.state.settings
        if (settings?.projectLeads ?? []).contains(where: { $0.sessionID == session.id }) {
            return .lead
        }
        if let coordinator = settings?.orchestratorThreadID, !coordinator.isEmpty, session.threadID == coordinator {
            return .orchestrator
        }
        return isWorker ? .worker : .session
    }

    static func canvasSubagents(_ summary: SessionSubagentSummary?) -> [CanvasSubagent] {
        OrchestrationSubagentSnapshot.ordered(summary?.items ?? []).map {
            CanvasSubagent(id: $0.threadID, title: $0.displayTitle, isActive: $0.isActive)
        }
    }
}
