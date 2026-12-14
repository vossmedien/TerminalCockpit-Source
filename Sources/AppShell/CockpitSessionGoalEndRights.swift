import CockpitInboxFeature
import CoreDomain
import Foundation

/// Who may end a tile's goal and what a failed end's receipt says (#146).
extension CockpitSessionGoalEnd {
    /// The tile itself, the operator path (nil caller), the lead whose worker it is or, for a worker,
    /// the bound lead of its project (`projectLead`): a worker another source started kept its goal
    /// loop with nobody able to end it (9B68E5, #146, 22.11.2026).
    static func permits(
        target: SessionID, caller: SessionID?, links: [SessionID: WorkerLink], projectLead: SessionID? = nil,
    ) -> Bool {
        guard let caller else { return true }
        return caller == target || links[target]?.parent == caller || projectLead == caller
    }

    /// True when only the project-lead right (not the tile, operator or linking lead) admits the end;
    /// that end is logged.
    static func admitsOnlyAsProjectLead(
        target: SessionID, caller: SessionID?, links: [SessionID: WorkerLink], projectLead: SessionID?,
    ) -> Bool {
        guard let caller, projectLead == caller else { return false }
        return !permits(target: target, caller: caller, links: links)
    }

    /// Reason code of a goal end the tile did not confirm; the helper reports such a receipt as `failed`.
    static let unconfirmedReason = "goal_end_unconfirmed"

    /// The receipt line of a failed end. The typing path's own wording ("der Auftrag bleibt in der
    /// Warteschlange") read as if the end still waited, while nothing was queued any more (9e2f4a71,
    /// #146: hours of "queued" expectations); the receipt now says it ended and what helps. Its Return
    /// may have gone out, so the goal state is checked before asking again.
    static func failureLine(label: String, error: Error) -> String {
        let named = CockpitDeferredGoalClears.named(error)
        let detail = named is ClaudeMigrationError
            ? String(localized: "Die Kachel hat /goal clear in der Frist nicht bestätigt.", bundle: .main)
            : named.localizedDescription
        return String(
            localized: """
            \(label): Zielende nicht bestätigt. \(detail) Nichts bleibt eingereiht; erst den Zielstand der \
            Kachel prüfen, dann erneut anfordern, die Session stoppen oder den Lead bzw. Nutzer bitten.
            """,
            bundle: .main,
        )
    }

    /// An end the tile holds back (an open dialog) or one already running for it is no failure: it
    /// still comes, and asking again would only double it.
    static func isPending(_ error: Error) -> Bool {
        error is ClaudeGoalClearHeldByDialog || error is AlreadyEnding
    }

    struct AlreadyEnding: LocalizedError {
        var errorDescription: String? {
            String(localized: "Ein Zielende dieser Kachel läuft bereits.", bundle: .main)
        }
    }
}

extension CockpitRootView {
    /// The bound lead of the project a worker tile belongs to; nil for any other tile.
    func projectLeadOfWorker(_ session: WorkspaceSession) -> SessionID? {
        guard isWorkerTile(session.id) else { return nil }
        return orchestration?.state.settings.projectLeads?.first { $0.projectID == session.projectID }?.sessionID
    }

    /// Why a tile may not answer another tile's dialog; nil when it may. A worker's own question form
    /// (AskUserQuestion, an agent's question tool, a listed text choice) is also its lead's to answer,
    /// like its goal end (#76: only the tile itself could). Only with the receipt's dialog id (a dialog
    /// only the transcript declares has none), and never a tool approval (Codex approval, a permission
    /// list on screen): those keep their own rules. With nothing open, the answer path says so itself.
    func foreignDialogAnswerRefusal(caller: SessionID, request: SessionDialogAnswerRequest) -> String? {
        let foreign = CockpitControlRefusal(.foreignTarget).localizedDescription
        guard let uuid = UUID(uuidString: request.session),
              let target = workspaceSessions.first(where: { $0.id.rawValue == uuid }), target.id != caller,
              CockpitSessionGoalEnd.permits(
                  target: target.id, caller: caller, links: CockpitWorkerLinks.shared.links,
                  projectLead: projectLeadOfWorker(target),
              ) else { return foreign }
        let recognized = openDialogQuestion(target.id)
        // Only a transcript-declared single-choice AskUserQuestion is read this way; it has no receipt id.
        let declared = recognized == nil ? visibleClaudeDialog(target) : nil
        let textChoice = recognized == nil && declared == nil && openTextChoiceQuestion(target.id) != nil
        guard recognized != nil || declared != nil || textChoice else { return nil }
        guard declared != nil || Self.leadMayAnswer(recognized, textChoice: textChoice, dialog: request.dialog) else {
            return String(
                localized: """
                Ein Lead beantwortet für seinen Worker nur dessen Frage (AskUserQuestion, Textauswahl) und nur \
                mit der Dialog-ID aus der Quittung; Freigaben nicht. Nichts gewählt.
                """,
                bundle: .main,
            )
        }
        let lead = caller.rawValue.uuidString, worker = target.id.rawValue.uuidString
        CockpitOrchestrationLog.logger.notice(
            "lead \(lead, privacy: .public) answers the question of worker \(worker, privacy: .public)",
        )
        return nil
    }

    /// Only an agent's own question form or a listed text choice, named by the receipt's dialog id; a tool
    /// approval (Codex approval, a permission list the screen shows) stays the worker's or the user's.
    static func leadMayAnswer(_ question: CockpitQuestion?, textChoice: Bool, dialog: String?) -> Bool {
        guard dialog != nil else { return false }
        guard let question else { return textChoice }
        return question.source != .codexApproval && AgentQuestionForm.asks(question)
    }
}

extension CockpitRootView {
    nonisolated static func requireObjective(_ expected: String?, current: String?) throws {
        guard let expected else { return }
        let trimmed = { (text: String?) in text?.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard trimmed(expected) == trimmed(current) else {
            throw NativeControlError(String(localized: "Das Ziel hat sich inzwischen geändert.", bundle: .main))
        }
    }
}
