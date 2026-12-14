import ClaudeCLIAdapter
import CockpitInboxFeature
import CodexAPI
import CoreDomain
import CryptoKit
import Foundation

/// A tool permission held open by a Claude `PermissionRequest` hook (`ClaudePermissionApprovals.pending`)
/// or a live Codex app-server approval request (`CodexNativePendingApproval`), answered through
/// `cockpit_session_answer` with `perm-…` and zero terminal keystrokes (TC#270).
/// Claude's own terminal-only dialog, AskUserQuestion, plan approvals and the usage-limit menu are not.
struct PermissionDialog {
    enum Source {
        case claudeHook(ClaudePermissionRequest)
        case codexProtocol(CodexNativePendingApproval)
    }

    let source: Source
    let token: String
    let text: String

    static let options = [
        TerminalChoice(number: 1, label: String(localized: "Erlauben", bundle: .main)),
        TerminalChoice(number: 2, label: String(localized: "Ablehnen", bundle: .main)),
    ]

    var summary: SessionDialogSummary {
        .init(prompt: text, options: Self.options.map { "\($0.number) \($0.label)" }, id: token)
    }

    static let usageLimitMenuCode = "USAGE_LIMIT_MENU"
    static let notAnswerableCode = "PERMISSION_DIALOG_NOT_ANSWERABLE"
    static let idRequiredCode = "PERMISSION_DIALOG_ID_REQUIRED"
    static let auditUnavailableCode = "PERMISSION_AUDIT_UNAVAILABLE"

    /// Claude Code's usage-limit menu ("What do you want to do?": stop and wait, wait and continue
    /// automatically, switch to usage credits). Option 1 ends the continuation, option 3 costs money.
    /// Any one of its options suffices, as a narrow tile may cut the others (merge with
    /// `ClaudeUsageLimitMenu` once 92fa834c is on main).
    static func isUsageLimitMenu(prompt: String?, choices: [TerminalChoice]) -> Bool {
        let labels = choices.map { $0.label.lowercased() }
        return IndependentHandoffContext.isQuotaChoice(labels.joined(separator: " "))
            || (prompt.map(IndependentHandoffContext.isQuotaChoice) ?? false)
            || labels.contains { label in usageLimitOptions.contains { label.hasPrefix($0) } }
    }

    private static let usageLimitOptions = [
        "stop and wait", "wait here, then continue", "switch to usage credits", "switch to extra usage",
    ]

    /// The hook gave up and Claude shows its own permission dialog: the last hook report opened a permission
    /// and still blocks. An AskUserQuestion call still open (it fires `PermissionRequest` too) is no permission,
    /// nor is Claude's plan approval (ExitPlanMode too), which takes its own path (`answerPlanApproval`).
    static func heldOnlyInTerminal(
        hookEvent: String, notification: String?, blocked: Bool, questionDeclared: Bool, prompt: String? = nil,
        choices: [TerminalChoice] = [],
    ) -> Bool {
        blocked && !questionDeclared && !isPlanApproval(prompt: prompt, choices: choices)
            &&
            (hookEvent == "PermissionRequest" ||
                (hookEvent == "Notification" && notification == "permission_prompt"))
    }
}

/// Who answers a permission dialog, decided after `CockpitControlGate` admitted the request's origin.
enum PermissionDialogResponder: Equatable {
    case lead(SessionID)
    case orchestrator
    case external(String)

    /// A tile only as the registered lead of the target's project, never the target itself.
    static func resolve(origin: ControlOrigin, target: SessionID, projectLead: SessionID?) -> Self? {
        switch origin {
        case let .external(agentID, _): .external(agentID)
        case .app: .orchestrator
        case let .managed(sessionID):
            UUID(uuidString: sessionID).map(SessionID.init(rawValue:)).flatMap {
                $0 == projectLead && $0 != target ? .lead($0) : nil
            }
        case .legacy: nil
        }
    }

    var name: String {
        switch self {
        case let .lead(session): "session:" + session.rawValue.uuidString.lowercased()
        case .orchestrator: "orchestrator"
        case let .external(agentID): "agent:" + agentID
        }
    }

    /// The origin as the log names it, also when it may not answer; external IDs are self-declared.
    static func named(_ origin: ControlOrigin) -> String {
        switch origin {
        case let .external(agentID, _): "agent:" + agentID
        case .app: "orchestrator"
        case let .managed(sessionID): "session:" + sessionID.lowercased()
        case .legacy: "unbekannt"
        }
    }
}

extension CockpitRootView {
    /// The hook's folder; tests name their own.
    @TaskLocal static var permissionDirectory: URL?

    /// The tool permission a Claude hook or live Codex app-server connection holds open right now.
    func openPermissionDialog(_ session: WorkspaceSession) -> PermissionDialog? {
        guard let binding = dialogBinding(session.id) else { return nil }
        if session.isClaudeSession {
            guard let request = ClaudePermissionApprovals.shared.pending[session.id],
                  !request.isQuestion, !request.isPlan else { return nil }
            let text = PermissionDialogAnswerAudit.permissionText(toolName: request.toolName, input: request.toolInput)
            let input = SHA256.hash(data: request.toolInput).map { String(format: "%02x", $0) }.joined()
            let token = CockpitSessionDialogIdentity.permissionToken(
                route: "hook", occurrence: request.requestID + ":" + input, text: text,
                options: PermissionDialog.options.map(\.label), binding: binding,
            )
            return .init(source: .claudeHook(request), token: token, text: text)
        }
        return openCodexPermissionDialog(session, binding: binding)
    }

    /// The usage-limit menu is never answered through the API, whoever asks (option 1 ends the
    /// continuation, option 3 costs money).
    func usageLimitMenuRefusal(_ session: WorkspaceSession) -> DialogAnswerOutcome? {
        guard let card = liveChoiceCard(session), ClaudeActivityMonitor.shared.limited.contains(session.id)
            || PermissionDialog.isUsageLimitMenu(prompt: card.prompt, choices: card.choices) else { return nil }
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        let why = String(localized: "Das Nutzungslimit-Menü wird per API nie gewählt; nichts gewählt.", bundle: .main)
        return .init(
            applied: false, line: "\(PermissionDialog.usageLimitMenuCode): \(label): \(why)",
            reason: PermissionDialog.usageLimitMenuCode,
        )
    }

    func liveChoiceCard(_ session: WorkspaceSession) -> (
        choices: [TerminalChoice], freeText: TerminalChoice?, prompt: String?,
    )? {
        guard session.isClaudeSession, let runtime = runtimeStore.runtime(for: session.id),
              runtime.lifecycle.isRunning else { return nil }
        return TerminalChoicePage.card(on: runtime.lifecycle.liveScreenText)
    }

    /// What a failed receipt names as open: a permission dialog first.
    func openDialogReceiptSummary(_ sessionID: SessionID) -> SessionDialogSummary? {
        workspaceSessions.first { $0.id == sessionID }.flatMap(openPermissionDialog)?.summary
            ?? openDialogSummary(sessionID)
    }

    /// Who may, exactly this dialog, then the answer; every attempt leaves its log entry.
    func answerPermission(
        _ dialog: PermissionDialog, request: SessionDialogAnswerRequest, session: WorkspaceSession,
        admission: Result<Void, any Error>,
    ) async -> DialogAnswerOutcome {
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        let responder = PermissionDialogResponder.resolve(
            origin: request.origin, target: session.id,
            projectLead: orchestration?.projectLead(for: session.projectID)?.sessionID,
        )
        let outcome = if case let .failure(error) = admission {
            DialogAnswerOutcome(
                applied: false, line: error.localizedDescription,
                reason: (error as? CockpitControlRefusal)?.code ?? "dialog_not_answered",
            )
        } else if let responder {
            await answerAdmittedPermission(dialog, request: request, session: session, label: label, as: responder)
        } else {
            DialogAnswerOutcome(
                applied: false, line: SessionControlRefusal.permissionAnswerForbidden.localizedDescription,
                reason: SessionControlRefusal.permissionAnswerForbiddenCode,
            )
        }
        await recordPermissionAnswer(dialog, request: request, session: session, outcome: outcome, label: label)
        return outcome
    }

    private func answerAdmittedPermission(
        _ dialog: PermissionDialog, request: SessionDialogAnswerRequest, session: WorkspaceSession, label: String,
        as responder: PermissionDialogResponder,
    ) async -> DialogAnswerOutcome {
        guard let named = request.dialog else {
            let why = String(
                localized: "Ein Berechtigungsdialog braucht seine Dialog-ID aus der Quittung",
                bundle: .main,
            )
            return .init(
                applied: false, line: PermissionDialog.idRequiredCode + ": \(label): " + why + "; nichts gewählt.",
                reason: PermissionDialog.idRequiredCode,
            )
        }
        guard named == dialog.token else {
            return .init(applied: false, line: String(
                localized: "\(label): Dialog \(named) ist nicht mehr offen, nichts gewählt. Offen ist \(dialog.token).",
                bundle: .main,
            ))
        }
        guard let choice = PermissionDialog.options.first(where: { $0.number == request.option }) else {
            return .init(applied: false, line: String(
                localized: "\(label): Option \(request.option) gibt es nicht.", bundle: .main,
            ))
        }
        // The record comes first: an answer that could not be logged is not given.
        guard await writeAudit(dialog, request: request, session: session, outcome: "attempt") else {
            return .init(
                applied: false, line: "\(PermissionDialog.auditUnavailableCode): \(label): nichts gewählt.",
                reason: PermissionDialog.auditUnavailableCode,
            )
        }
        let taken = switch dialog.source {
        case let .claudeHook(hookRequest):
            await answerHookPermission(hookRequest, session: session.id, choice: choice, label: label)
        case let .codexProtocol(approval):
            await answerCodexProtocolPermission(approval, session: session, choice: choice, label: label)
        }
        guard taken.applied else { return taken }
        let answered = String(localized: "Berechtigung mit Option \(choice.number) beantwortet", bundle: .main)
        return .init(applied: true, line: "\(label): \(answered) (\(choice.label)), \(responder.name).", reason: nil)
    }
}

/// The answer itself and its record.
extension CockpitRootView {
    /// The hook's response file for exactly this request; `done` once the hook took it. A hook that gave up
    /// meanwhile never reads it: it is removed again and Claude's own dialog stays open.
    private func answerHookPermission(
        _ request: ClaudePermissionRequest, session: SessionID, choice: TerminalChoice, label: String,
    ) async -> DialogAnswerOutcome {
        let directory = Self.permissionDirectory ?? ClaudeUsageBridge.directory
        guard ClaudePermissionApprovals.shared.respond(
            request, for: session, decision: choice.number == 1 ? .allow : .deny, directory: directory,
        ) else {
            return .init(applied: false, line: String(
                localized: "\(label): Die Hook-Antwort konnte nicht geschrieben werden; nichts gewählt.", bundle: .main,
            ))
        }
        let response = ClaudePermissionRequest.responseFileURL(
            tile: session.rawValue, requestID: request.requestID, directory: directory,
        )
        let deadline = ContinuousClock.now.advanced(by: DialogAnswerConfirmation.timeout)
        // Abfrageschleife: the hook polls its response file every 0.2 s; bounded by the confirmation time.
        let store = PermissionDialogAnswerAuditStore.shared
        while await store.exists(response), ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { break }
        }
        guard await store.exists(response) else { return .init(applied: true, line: "") }
        await store.remove(response)
        return .init(applied: false, line: String(
            localized: "\(label): Der Hook hat die Antwort nicht abgeholt; der Dialog wartet jetzt im Terminal.",
            bundle: .main,
        ), reason: "dialog_answer_unconfirmed")
    }

    @discardableResult
    private func writeAudit(
        _ dialog: PermissionDialog, request: SessionDialogAnswerRequest, session: WorkspaceSession, outcome: String,
    ) async -> Bool {
        let entry = PermissionDialogAnswerAuditEntry(
            at: Date(), responder: PermissionDialogResponder.named(request.origin),
            target: session.id.rawValue.uuidString.lowercased(), dialog: dialog.text, dialogID: request.dialog,
            option: request.option,
            optionLabel: PermissionDialog.options.first { $0.number == request.option }?.label,
            outcome: outcome, requestID: request.id,
        )
        do {
            try await PermissionDialogAnswerAudit.append(entry)
            return true
        } catch {
            CockpitOrchestrationLog.logger.error("permission answer \(request.id, privacy: .public) not logged")
            return false
        }
    }

    /// The durable log entry for every attempt's outcome; an answer taken is also named in the coordinator chat.
    func recordPermissionAnswer(
        _ dialog: PermissionDialog, request: SessionDialogAnswerRequest, session: WorkspaceSession,
        outcome: DialogAnswerOutcome, label: String,
    ) async {
        let result = outcome.applied ? "applied" : outcome.reason ?? "dialog_not_answered"
        await writeAudit(dialog, request: request, session: session, outcome: result)
        let responder = PermissionDialogResponder.named(request.origin)
        CockpitOrchestrationLog.logger.notice(
            "permission answer \(request.id, privacy: .public) by \(responder, privacy: .public): \(result)",
        )
        guard outcome.applied else { return }
        let title = String(localized: "**Berechtigung per API beantwortet**", bundle: .main)
        let chosen = PermissionDialog.options.first { $0.number == request.option }?.label ?? String(request.option)
        await orchestration?.noteInChat(
            "\(title) · \(label): „\(dialog.text.prefix(80))“ → \(chosen) · \(responder)", visible: true,
        )
    }
}
