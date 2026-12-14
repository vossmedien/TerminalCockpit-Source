import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    /// The direct user chat uses the same durable, exact-bound restore as the public CLI.
    /// Peer information has no authority to invoke this action through the chat controller.
    func reopenSessionForCoordinator(_ session: WorkspaceSession, action: OrchestratorAction) async throws -> String {
        guard action.kind == .reopenSession,
              let id = action.handoffID, UUID(uuidString: id) != nil,
              let thread = session.threadID, !thread.isEmpty else {
            throw NativeControlError("Originalthread oder stabile handoff_id fehlt; nichts gestartet.")
        }
        let request = try SessionReopenRequest(
            id: id, sessionID: session.id.rawValue.uuidString,
            accountID: session.accountID.rawValue.uuidString,
            expectedThreadID: thread, expectedWorkingDirectory: session.path,
            releaseSessionLatch: true, origin: .app,
        )
        let inbox = SessionReopenInbox(inbox: .standard)
        let admitted = try await Task.detached(priority: .utility) { try inbox.submit(request) }.value
        if admitted.phase == .queued {
            await runSessionReopenControlCycle()
        }
        let receipt = try await Task.detached(priority: .utility) { try inbox.status(id: request.id) }.value
        switch receipt.phase {
        case .opened, .noOp:
            guard receipt.request.hasSameIntent(as: request),
                  let pid = receipt.processID, receipt.processStartedAt != nil,
                  receipt.workingDirectory == session.path else {
                throw NativeControlError("Fortsetzung ohne bestätigte Originalbindung; Quittung prüfen.")
            }
            return "\(session.project) · \(session.session): Originalthread \(thread) läuft als PID \(pid). "
                + "Das bestehende Goal blieb unverändert."
        case .queued, .opening:
            throw NativeControlError("Fortsetzung läuft; Quittung \(request.id) prüfen, nicht neu starten.")
        case .refused, .unknown:
            throw NativeControlError(
                "Fortsetzung \(receipt.phase.rawValue): \(receipt.detail ?? "Ursache unbekannt"). "
                    + "Quittung \(request.id) prüfen; unbekannte Wirkung nicht wiederholen.",
            )
        }
    }
}
