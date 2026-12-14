import CockpitInboxFeature
import CoreDomain
import Foundation

/// Claude's plan approval (ExitPlanMode) as its own dialog on screen; it fires `PermissionRequest` like a tool
/// permission, so it was refused as one only the terminal holds (TC#147 follow-up, TC#307). Its option 1 may
/// switch the session to bypass permissions: `cockpit_session_answer` admits an allowed external agent, the
/// target project's bound lead or the orchestrator (`PermissionDialogResponder`), only with the dialog id a
/// receipt named, and logs every attempt. The tile itself never approves its own plan, and lead/orchestrator
/// may select a bypass-permissions option only when the tile was already launched in bypass mode.
extension PermissionDialog {
    static let planAnswerForbiddenCode = "PLAN_APPROVAL_FORBIDDEN"

    /// Option labels only Claude's plan dialog draws. The prompt alone could be a file name the model chose
    /// ("Do you want to create …?"), the options of a permission dialog are Claude's own.
    private static let planOptions = ["manually approve edits", "keep planning", "tell claude what to change"]
    private static let bypassOptionMarkers = [
        "bypass", "dangerously", "auto-accept", "no further prompts", "skip permissions",
    ]

    static func isPlanApproval(prompt: String?, choices: [TerminalChoice]) -> Bool {
        let promptText = prompt ?? ""
        let matchesPrompt = CockpitPlanStart.isPlanApproval(promptText)
            || promptText.localizedCaseInsensitiveContains("would you like to proceed?")
        return matchesPrompt && choices.contains { choice in
            planOptions.contains { choice.label.localizedCaseInsensitiveContains($0) }
        }
    }

    static func switchesToBypassPermissions(_ optionLabel: String?) -> Bool {
        guard let optionLabel else { return false }
        return bypassOptionMarkers.contains { optionLabel.localizedCaseInsensitiveContains($0) }
    }
}

extension CockpitRootView {
    /// The prompt of the plan approval a Claude tile shows right now.
    func openPlanApproval(_ session: WorkspaceSession) -> String? {
        guard ClaudePermissionApprovals.shared.pending[session.id]?.isQuestion != true,
              let card = liveChoiceCard(session),
              PermissionDialog.isPlanApproval(prompt: card.prompt, choices: card.choices) else { return nil }
        return card.prompt
    }

    /// Who may, the named dialog, then the press on screen (`answerDialog`); every attempt leaves its log entry.
    func answerPlanApproval(
        _ prompt: String, request: SessionDialogAnswerRequest, session: WorkspaceSession,
        admission: Result<CockpitControlGate.Admitted, any Error>,
    ) async -> DialogAnswerOutcome {
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        // The option as the dialog shows it before the press: once taken, the screen shows the next dialog.
        let option = liveChoiceCard(session)?.choices.first { $0.number == request.option }?.label
        let projectLead = orchestration?.projectLead(for: session.projectID)?.sessionID
        let audit = { (outcome: String) in
            await self.auditPlan(prompt, request: request, session: session, option: option, outcome: outcome)
        }
        if let refusal = Self.planRefusal(
            request, session: session, optionLabel: option, projectLead: projectLead, label: label,
            admission: admission,
        ) {
            _ = await audit(refusal.reason ?? "")
            return refusal
        }
        // The record comes first: an answer that could not be logged is not given.
        guard await audit("attempt") else {
            return .init(
                applied: false, line: "\(PermissionDialog.auditUnavailableCode): \(label): nichts gewählt.",
                reason: PermissionDialog.auditUnavailableCode,
            )
        }
        let outcome = await answerDialog(request)
        let result = outcome.applied ? "applied" : outcome.reason ?? "dialog_not_answered"
        _ = await audit(result)
        CockpitOrchestrationLog.logger.notice("plan approval \(request.id, privacy: .public): \(result)")
        if outcome.applied {
            let responder = PermissionDialogResponder.named(request.origin)
            await orchestration?.noteInChat(
                "**Planfreigabe per API** · \(label): Option \(request.option) (\(option ?? "–")) · \(responder)",
                visible: true,
            )
        }
        return outcome
    }

    private static func planRefusal(
        _ request: SessionDialogAnswerRequest, session: WorkspaceSession, optionLabel: String?,
        projectLead: SessionID?, label: String, admission: Result<CockpitControlGate.Admitted, any Error>,
    ) -> DialogAnswerOutcome? {
        if case let .failure(error) = admission {
            return .init(
                applied: false, line: error.localizedDescription,
                reason: (error as? CockpitControlRefusal)?.code ?? "dialog_not_answered",
            )
        }
        guard let responder = PermissionDialogResponder.resolve(
            origin: request.origin, target: session.id, projectLead: projectLead,
        ) else {
            let code = PermissionDialog.planAnswerForbiddenCode
            let why = "Eine Planfreigabe wählt per API nur der Projekt-Lead, der Orchestrator "
                + "oder ein erlaubter externer Agent; nichts gewählt."
            return .init(applied: false, line: "\(code): \(label): \(why)", reason: code)
        }
        guard request.dialog != nil else {
            let code = PermissionDialog.idRequiredCode
            let why = "Eine Planfreigabe braucht ihre Dialog-ID aus der Quittung; nichts gewählt."
            return .init(applied: false, line: "\(code): \(label): \(why)", reason: code)
        }
        // TC#307: lead/orchestrator must not escalate a non-bypass tile into BYPASS PERMISSIONS (fail-closed if unreadable).
        if case .external = responder {
            return nil
        }
        let tileAllowsBypass = ClaudeSessionSupport.permissionMode(for: session.permissions) == .bypassPermissions
        if !tileAllowsBypass, optionLabel == nil || PermissionDialog.switchesToBypassPermissions(optionLabel) {
            let code = PermissionDialog.planAnswerForbiddenCode
            let why = "Option \(request.option) würde auf Bypass-Rechte erhöhen oder ist nicht eindeutig lesbar; "
                + "diese Kachel läuft ohne Bypass. Bitte eine Option ohne Rechteerweiterung wählen."
            return .init(applied: false, line: "\(code): \(label): \(why)", reason: code)
        }
        return nil
    }

    @discardableResult
    private func auditPlan(
        _ prompt: String, request: SessionDialogAnswerRequest, session: WorkspaceSession, option: String?,
        outcome: String,
    ) async -> Bool {
        let entry = PermissionDialogAnswerAuditEntry(
            at: Date(), responder: PermissionDialogResponder.named(request.origin),
            target: session.id.rawValue.uuidString.lowercased(), dialog: "ExitPlanMode: " + prompt,
            dialogID: request.dialog, option: request.option, optionLabel: option, outcome: outcome,
            requestID: request.id,
        )
        do {
            try await PermissionDialogAnswerAudit.append(entry)
            return true
        } catch {
            CockpitOrchestrationLog.logger.error("plan approval \(request.id, privacy: .public) not logged")
            return false
        }
    }
}
