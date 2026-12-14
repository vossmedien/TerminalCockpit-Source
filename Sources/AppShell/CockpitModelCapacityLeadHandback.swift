import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ProjectFeature
import ReleaseChannelFeature

extension CockpitRootView {
    /// Record only derived flags from the exact cached sample; never export terminal or question text.
    func recordModelCapacityObservation(
        _ session: WorkspaceSession, assessment: CodexModelCapacityError.Assessment,
        liveScreen: Bool, waiting: CodexNativeWaitingSnapshot?,
    ) {
        let available = waiting != nil
        let status = waiting?.nativeThreadStatus?.rawValue ?? "unavailable"
        let evidence = waiting?.hasTurnActivityEvidence == true
        let active = waiting?.activeTurnID != nil
        let pending = waiting.map {
            $0.pending != nil || !$0.pendingAsyncQuestions.isEmpty || !$0.liveAsyncQuestions.isEmpty
        } ?? false
        CockpitOrchestrationLog.logger.notice(
            """
            capacity observation session=\(session.id.rawValue, privacy: .public) \
            screen=\(assessment.rawValue, privacy: .public) live=\(liveScreen) \
            waitingAvailable=\(available) waiting=\(status, privacy: .public) \
            evidence=\(evidence) active=\(active) pending=\(pending)
            """,
        )
    }

    /// The existing bounded recovery owns retries. Its receipt also gives the project lead an
    /// event for goal-free sessions; a held or uncertain send never authorizes a second attempt.
    func notifyLeadOfModelCapacity(
        _ session: WorkspaceSession, episode: CockpitModelCapacityRecovery.Episode,
        receipt: NativeInstructionReceipt,
    ) async {
        guard let lead = runningProjectLead(of: session.projectID), lead.id != session.id,
              !scopeStopped(session), !CockpitManualGoalPauses.holds(session),
              CockpitModelCapacityRecovery.shared.episodes[session.id] === episode,
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning,
              CockpitModelCapacityRecovery.identity(session, lifecycle: lifecycle) == episode.identity
        else { return }
        let leadBinding = CockpitStalledGoals.binding(lead)
        guard !episode.notifiedLeads.contains(leadBinding) else { return }
        let id = "model-capacity-" + receipt.receiptID.uuidString.lowercased() + "-" + leadBinding
        let inbox = DelegationInbox.standard
        do {
            if try await CockpitStalledGoals.noteExists(id, inbox: inbox, journal: .shared) {
                episode.notifiedLeads.insert(leadBinding)
                return
            }
        } catch { return }
        guard CockpitModelCapacityRecovery.shared.episodes[session.id] === episode,
              CockpitModelCapacityRecovery.identity(session, lifecycle: lifecycle) == episode.identity,
              !scopeStopped(session), !CockpitManualGoalPauses.holds(session),
              runningProjectLead(of: session.projectID).map({ CockpitStalledGoals.binding($0) })
              == CockpitStalledGoals.binding(lead) else { return }
        let note = SessionNoteRequest(
            id: id, senderID: session.id.rawValue.uuidString, targetID: lead.id.rawValue.uuidString,
            text: Self.modelCapacityHandback(session: session.session, receipt: receipt),
            hints: .init(
                sessionID: session.id.rawValue.uuidString, processAncestors: [],
                accountID: session.accountID.rawValue.uuidString, workingDirectory: session.path,
            ),
        )
        if (try? inbox.submit(note)) != nil {
            episode.notifiedLeads.insert(leadBinding)
        }
    }

    static func modelCapacityHandback(session: String, receipt: NativeInstructionReceipt) -> String {
        """
        [Cockpit] \(session): Das gewählte Modell ist vorübergehend ausgelastet; dies ist keine Kontoquota.
        Bestehende Recovery \(receipt.intentID), Receipt \(receipt.receiptID.uuidString), Status \(receipt.phase
            .rawValue).
        Die bestehende Recovery besitzt begrenzte Wiederholungen nach 30/60/120 Sekunden. Als Projektlead prüfe \
        ihren Abschluss und den nächsten konkreten Schritt in dieser bestehenden Session; während der Recovery \
        kein paralleles „Fahre fort“. waiting/sending/submitted/unknown zuerst nativ klären; \
        niemals blind wiederholen. \
        Keine neue Session oder Goal, keine Accountreserve umgehen; manuelle Pausen und Stopps erhalten.
        """
    }
}
