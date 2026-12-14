import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature

/// TC#281: a question YOLO leaves to the user as critical also tells the asking worker's lead at once, as a
/// Cockpit note: the lead learns that its worker is blocked (e.g. a mandatory tool is missing on its host)
/// instead of nobody hearing of it while the question waits. Information only: the answer stays the user's.
extension CockpitYoloAnswerRecord {
    static func leadNotice(_ question: CockpitQuestion, reason: String, tile: String?) -> String {
        String(
            localized: """
            [Cockpit] Rückfrage von \(asker(question, tile: tile)) bleibt beim Nutzer (YOLO beantwortet sie \
            nicht): „\(excerpt(question))“ · Grund: \(reason). Als Projekt-Lead: prüfe, ob du die Ursache \
            beheben kannst, oder melde sie mit Owner dem Orchestrator.
            """,
            bundle: .main,
        )
    }

    /// One note per dialog instance and lead, also across app restarts (`CockpitStalledGoals.noteExists`).
    @MainActor
    static func leadNoticeID(_ question: CockpitQuestion, lead: SessionID) -> String {
        "yolo-critical-" + CockpitInstructionReceipts.digest(CockpitYoloAnswerLedger.dialogKey(question))
            + "-" + lead.rawValue.uuidString.lowercased()
    }
}

extension CockpitRootView {
    /// A critical question stays the user's: the timeline says so and its lead hears of it at once.
    func leaveCriticalYoloQuestion(
        _ question: CockpitQuestion, reason: String, orchestration: OrchestrationController,
    ) {
        CockpitOrchestrationLog.logger.notice(
            "yolo chain left \(question.project, privacy: .public) to the user: critical",
        )
        let record = CockpitYoloAnswerRecord.critical(question, reason: reason, tile: yoloTileTitle(question))
        Task {
            await orchestration.noteInChat(record)
            await notifyLeadOfCriticalYoloQuestion(question, reason: reason)
        }
    }

    /// The asking session's lead: its delegating parent, else its project's running lead; never itself.
    private func criticalYoloLead(of session: WorkspaceSession) -> WorkspaceSession? {
        let parent = CockpitYoloAnswerLedger.shared.workerLinks().links[session.id]?.parent
        let lead = parent.flatMap { id in
            workspaceSessions.first { $0.id == id && runtimeStore.runtime(for: id)?.lifecycle.isRunning == true }
        } ?? runningProjectLead(of: session.projectID)
        return lead?.id == session.id ? nil : lead
    }

    func notifyLeadOfCriticalYoloQuestion(_ question: CockpitQuestion, reason: String) async {
        guard let session = workspaceSessions.first(where: { $0.id == question.sessionID }),
              let lead = criticalYoloLead(of: session) else { return }
        let id = CockpitYoloAnswerRecord.leadNoticeID(question, lead: lead.id)
        let inbox = DelegationInbox.standard
        // An unreadable journal does not swallow the one notice: the ledger asks only once per question.
        if await (try? CockpitStalledGoals.noteExists(id, inbox: inbox, journal: .shared)) == true {
            return
        }
        guard questionCenter.question(id: question.id) != nil,
              let current = workspaceSessions.first(where: { $0.id == session.id }),
              criticalYoloLead(of: current)?.id == lead.id else { return }
        let note = SessionNoteRequest(
            id: id, senderID: session.id.rawValue.uuidString, targetID: lead.id.rawValue.uuidString,
            text: CockpitYoloAnswerRecord.leadNotice(question, reason: reason, tile: yoloTileTitle(question)),
            hints: .init(
                sessionID: session.id.rawValue.uuidString, processAncestors: [],
                accountID: session.accountID.rawValue.uuidString, workingDirectory: session.path,
            ),
        )
        if (try? inbox.submit(note)) == nil {
            CockpitOrchestrationLog.logger.error("yolo chain could not tell the lead of a critical question")
        }
    }
}
