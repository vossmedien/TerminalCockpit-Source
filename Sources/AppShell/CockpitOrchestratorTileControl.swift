import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// Explicit user action, or the coordinator/own lead closing a verified completed Goal.
    func closeTileForCoordinator(
        _ action: OrchestratorAction,
        origin: SessionID?,
        userDirected: Bool,
    ) async throws -> String {
        let target = try nativeControlTargets(action.session, includesClaude: true, asking: origin)
        guard target.count == 1, let session = target.first else {
            throw NativeControlError("Bitte genau eine Kachel nennen; „alle“ wird nicht geschlossen.")
        }
        // nil origin is the existing direct-user chat path; preserve explicit manual closing.
        if origin != nil, !userDirected {
            guard origin == nil || origin == session.id || CockpitWorkerLinks.shared.links[session.id]?
                .parent == origin,
                canDeactivateSession(session) else {
                throw NativeControlError("Nur der Orchestrator oder zuständige Lead schließt eine erledigte Session.")
            }
            try await CockpitTypingLock.tryRun(session.id) {
                guard try await verifiedSessionIdle(session, requireComplete: true),
                      canDeactivateSession(session, holdingTypingLock: true) else {
                    throw NativeControlError("Zielabschluss oder beendete native Arbeit nicht bestätigt.")
                }
                try await closeSessionTile(session, reason: "Vom Orchestrator oder Lead geschlossen")
            }
        } else {
            try await closeSessionTile(session, reason: "Auf Nutzerwunsch im Orchestrator-Chat geschlossen")
        }
        return "\(session.project) · \(session.session): Session beendet, Kachel geschlossen "
            + "(unter „Geschlossene Kacheln“ wiederherstellbar)."
    }

    /// "diese" or nothing is the asking session; otherwise a session title, project or tile ID.
    func resolveSession(_ reference: String?, origin: SessionID?) -> WorkspaceSession? {
        try? requireSession(reference, origin: origin)
    }

    /// The one tile a reference names; an ambiguous or unknown name fails with the IDs to use.
    func requireSession(_ reference: String?, origin: SessionID?) throws -> WorkspaceSession {
        let running = workspaceSessions.filter { runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true }
        let name = reference ?? "diese"
        switch OrchestratorSessionMatch.resolve(reference, origin: origin, all: workspaceSessions, running: running) {
        case let .session(session):
            return session
        case let .ambiguous(candidates):
            let ids = candidates.map(SessionDisplayName.shortID).joined(separator: ", ")
            throw NativeControlError(String(
                localized: "„\(name)“ passt auf mehrere Kacheln (\(ids)) – nenne die Kachel-ID.", bundle: .main,
            ))
        case .none:
            throw NativeControlError(String(localized: "Keine Kachel „\(name)“ gefunden.", bundle: .main))
        }
    }
}
