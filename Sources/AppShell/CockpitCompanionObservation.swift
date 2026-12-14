import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func companionGoalStatus(
        session: WorkspaceSession, task: OrchestrationTask?, live: OrchestrationRuntimeSnapshot?,
    ) -> String? {
        guard let task, let identity = task.responsibleSession,
              OrchestrationCurrentSession.matches(identity, session), let live, live.identity == identity,
              live.capturedAt >= Date().addingTimeInterval(-300)
        else { return nil }
        // The Mac's 90 s decision: a newer confirmed absence supersedes an older snapshot Goal.
        let fresh = live.capturedAt >= Date().addingTimeInterval(-90) ? live : nil
        return freshGoalStatus(for: session, snapshot: fresh)
    }

    func companionSessionObservation(
        session: WorkspaceSession, task: OrchestrationTask?, live: OrchestrationRuntimeSnapshot?,
    ) -> CompanionObservation? {
        guard let task else { return nil }
        guard let identity = task.responsibleSession,
              OrchestrationCurrentSession.matches(identity, session), let live, live.identity == identity,
              live.capturedAt >= Date().addingTimeInterval(-300)
        else {
            return .init(
                state: .unavailable,
                detail: "Vom Mac liegt für diese Session gerade kein aktueller Stand vor.",
            )
        }
        let time = live.capturedAt.formatted(date: .omitted, time: .standard)
        return .init(state: .partial, detail: String(
            localized: "Stand von \(time); ältere Einträge können fehlen.",
            bundle: .main,
        ))
    }

    func companionOrchestratorObservation(
        _ orchestration: OrchestrationController, now: Date,
    ) -> CompanionObservation? {
        if orchestration.reconnectRequested {
            return .init(state: .unavailable, detail: "Die Verbindung zum Orchestrator wird erneuert.")
        }
        let cutoff = now.addingTimeInterval(-300)
        // A model assessment timestamp is not a native read receipt. Without a fresh bound
        // session snapshot the mirror leaves availability unknown instead of claiming failure.
        guard orchestration.liveSnapshots.values.contains(where: { $0.capturedAt >= cutoff }) else { return nil }
        return .init(state: .partial, detail: "Aktueller Stand; ältere Einträge können fehlen.")
    }
}
