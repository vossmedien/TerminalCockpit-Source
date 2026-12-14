import AutomationDomain
import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// The registered lead of a worker's project answers the worker's question by text too (TC#76, user line
    /// 26.11.2026: what is not critical, lead or YOLO answer). Never a tool approval (`toolApprovalOpen`: no
    /// agent's own question form, a Codex approval, or a hook approval or plan waiting in the tile), never what
    /// YOLO leaves to the user (`CockpitYoloAnswerPolicy.criticalReason`, wider than protected ground; the
    /// entry's body is bounded, the question's whole text and the dialog on screen count). Only a question.
    static func leadMayAnswerWorker(
        _ caller: String, on event: InboxEvent, workerLead: SessionID?, toolApprovalOpen: Bool,
        questionTexts: [String],
    ) -> Bool {
        guard event.kind == .question, !toolApprovalOpen, let workerLead, caller.hasPrefix("session:"),
              caller.dropFirst("session:".count) == workerLead.rawValue.uuidString.lowercased()
        else { return false }
        return !([event.body] + questionTexts).contains {
            CockpitYoloAnswerPolicy.criticalReason($0, publishingStrictly: false) != nil
        }
    }

    /// Nil when the caller may answer the entry: its session, an allowed external agent, or the worker's lead
    /// for the entry's own open agent question. A lead learns why not; right after a start it waits instead.
    func inboxCallerRefusal(_ request: InboxActionRequest, item: InboxItem) -> InboxAnswerAttempt? {
        let external = ExternalAgentControlSetting.isOn
        if Self.inboxCallerMayAct(request.caller, on: item.event, externalAllowed: external) {
            return nil
        }
        let denied = InboxAnswerAttempt.failed("Keine Berechtigung für diese Mitteilung.")
        guard let sessionID = item.event.source.sessionID,
              let session = windowRegistry.hotSession(for: sessionID) else { return denied }
        let links = CockpitWorkerLinks.shared
        guard links.links[sessionID] != nil || links.externalLinks[sessionID] != nil,
              let lead = orchestration?.projectLead(for: session.projectID)?.sessionID,
              request.caller == "session:" + lead.rawValue.uuidString.lowercased() else { return denied }
        // The entry's own open question; the lead never answers a closed or re-asked one, nor sends a note.
        guard let question = questionCenter.desk.first(where: { open in
            open.sessionID == sessionID
                && inboxQuestionOccurrence(open).map(CockpitInboxProjection.questionEventID) == item.id
        }) else {
            let afterStart = item.event.status == .waiting
                && Date().timeIntervalSince(CockpitInboxAnswerQueue.shared.startedAt)
                < CockpitInboxAnswerQueue.recognitionGrace
            return afterStart ? .notReady(Self.notRecognizedYetText) : .failed(Self.leadQuestionClosedText)
        }
        let hookApproval = ClaudePermissionApprovals.shared.pending[sessionID].map { !$0.isQuestion } ?? false
        let protocolApproval = openCodexApproval(for: session) != nil || isClaudeTerminalOnlyPermission(session)
        let approval = question.source == .codexApproval || protocolApproval || !AgentQuestionForm.asks(question)
        let screen = runtimeStore.runtime(for: sessionID).flatMap { runtime in
            runtime.lifecycle.isRunning ? TerminalChoiceParser.dialogText(in: runtime.lifecycle.liveScreenText) : nil
        }
        let allowed = Self.leadMayAnswerWorker(
            request.caller, on: item.event, workerLead: lead, toolApprovalOpen: approval || hookApproval,
            questionTexts: [CockpitYoloAnswerPolicy.judgedText(question), screen ?? ""],
        )
        return allowed ? nil : .failed(Self.leadUserOnlyText)
    }

    static let leadQuestionClosedText = """
    Die Rückfrage ist nicht mehr offen; ein Lead beantwortet nur die offene Agentenfrage seines Workers. \
    Nichts zugestellt.
    """
    static let leadUserOnlyText = """
    Tool-Freigaben und Kritisches (Produktion, Deploy, Geld, Zugangsdaten, Löschen von Nutzerdaten) \
    beantwortet nur der Nutzer; nichts zugestellt.
    """

    func openCodexPermissionDialog(
        _ session: WorkspaceSession, binding: CockpitSessionDialogIdentity.Binding,
    ) -> PermissionDialog? {
        guard session.providerDescriptor.supportsCodexGoalProtocol,
              let approval = openCodexApproval(for: session) else { return nil }
        let text = PermissionDialogAnswerAudit.oneLine(approval.summary)
        let token = CockpitSessionDialogIdentity.permissionToken(
            route: "codex-protocol", occurrence: approval.occurrenceID, text: text,
            options: PermissionDialog.options.map(\.label), binding: binding,
        )
        return .init(source: .codexProtocol(approval), token: token, text: text)
    }

    func openCodexApproval(for session: WorkspaceSession) -> CodexNativePendingApproval? {
        guard session.providerDescriptor.supportsCodexGoalProtocol else { return nil }
        return CockpitNativeQuestions.liveEntry(
            for: session, runtime: runtimeStore.runtime(for: session.id),
        )?.snapshot.liveApprovals.first
    }

    func isClaudeTerminalOnlyPermission(_ session: WorkspaceSession) -> Bool {
        guard session.isClaudeSession else { return false }
        let card = liveChoiceCard(session)
        return PermissionDialog.isHeldOnlyInTerminal(
            sessionID: session.id, prompt: card?.prompt, choices: card?.choices ?? [],
        )
    }

    /// A permission dialog only Claude's terminal still holds (its hook gave up): never answered via API.
    func terminalPermissionRefusal(_ session: WorkspaceSession) -> DialogAnswerOutcome? {
        guard isClaudeTerminalOnlyPermission(session) else { return nil }
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        let why = String(
            localized: "Der Berechtigungsdialog wartet nur noch im Terminal; bitte in der Kachel antworten.",
            bundle: .main,
        )
        return .init(
            applied: false, line: "\(PermissionDialog.notAnswerableCode): \(label): \(why)",
            reason: PermissionDialog.notAnswerableCode,
        )
    }

    /// Answers a live Codex approval request directly over the app-server protocol (zero keystrokes, TC#270).
    func answerCodexProtocolPermission(
        _ approval: CodexNativePendingApproval, session: WorkspaceSession, choice: TerminalChoice, label: String,
    ) async -> DialogAnswerOutcome {
        guard let sessionCommands, let threadID = session.threadID, threadID == approval.threadID else {
            return .init(applied: false, line: String(
                localized: "\(label): Keine aktive Protokollverbindung für die Codex-Freigabe; nichts gewählt.",
                bundle: .main,
            ))
        }
        let expectedPID = runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier
        do {
            let resolved = try await sessionCommands.answerNativeApproval(
                accountID: session.accountID, threadID: threadID, occurrenceID: approval.occurrenceID,
                connectionID: approval.connectionID, allow: choice.number == 1,
                authorize: { @MainActor [self] in
                    guard let current = windowRegistry.hotSession(for: session.id),
                          current.accountID == session.accountID, current.threadID == threadID,
                          runtimeStore.runtime(for: session.id)?.lifecycle.processIdentifier == expectedPID
                    else { throw SessionInputNotWanted() }
                },
            )
            guard resolved else {
                return .init(applied: false, line: String(
                    localized: "\(label): Antwort gesendet, Codex hat die Erledigung nicht binnen 15 s bestätigt.",
                    bundle: .main,
                ), reason: "dialog_answer_unconfirmed")
            }
            return .init(applied: true, line: "", reason: nil)
        } catch {
            return .init(applied: false, line: "\(label): \(error.localizedDescription)")
        }
    }

    /// Strips terminal-key choices from GUI cards for Claude terminal-only permissions (marked fallback)
    /// and live Codex protocol approvals (answered via banner or `cockpit_session_answer`, zero keys).
    func withoutTerminalPermissionKeys(_ questions: [CockpitQuestion]) -> [CockpitQuestion] {
        syncCodexProtocolApprovals()
        return questions.map { question in
            guard let session = windowRegistry.hotSession(for: question.sessionID) else { return question }
            if session.isClaudeSession, question.dialog == nil, !ClaudeComputerUsePrompt.isGrant(question),
               isClaudeTerminalOnlyPermission(session) {
                var fallback = question
                fallback.choices = []
                fallback.freeTextChoice = nil
                if !fallback.question.contains(PermissionDialog.terminalFallbackNotice) {
                    fallback = CockpitQuestion(
                        sessionID: fallback.sessionID, project: fallback.project,
                        question: fallback.question + "\n\n" + PermissionDialog.terminalFallbackNotice,
                        route: .openOnly,
                    )
                    fallback.origin = question.origin
                    fallback.occurrenceID = question.occurrenceID
                    fallback.askedAt = question.askedAt
                }
                return fallback
            }
            if session.providerDescriptor.supportsCodexGoalProtocol,
               question.source == .codexApproval, openCodexApproval(for: session) != nil {
                var protocolOnly = question
                protocolOnly.choices = []
                protocolOnly.freeTextChoice = nil
                return protocolOnly
            }
            return question
        }
    }

    private func syncCodexProtocolApprovals() {
        var next: [SessionID: CodexNativePendingApproval] = [:]
        for session in workspaceSessions where session.providerDescriptor.supportsCodexGoalProtocol {
            if let approval = openCodexApproval(for: session) {
                next[session.id] = approval
            }
        }
        CockpitCodexProtocolApprovals.shared.publish(next)
        CockpitCodexProtocolApprovals.shared.respond = { [self] sessionID, approval, allow in
            guard let session = windowRegistry.hotSession(for: sessionID) else { return false }
            let choice = PermissionDialog.options[allow ? 0 : 1]
            let label = SessionDisplayName.label(for: session, among: workspaceSessions)
            return await answerCodexProtocolPermission(approval, session: session, choice: choice, label: label).applied
        }
    }
}

extension PermissionDialog {
    /// Tests name the tiles whose last hook report holds a permission only the terminal shows.
    @TaskLocal static var heldOnlyInTerminalSessions: Set<SessionID>?

    /// True while a Claude tile has no active hook request and its last hook report still blocks on a permission.
    @MainActor
    static func isHeldOnlyInTerminal(sessionID: SessionID, prompt: String? = nil, choices: [TerminalChoice] = [])
        -> Bool {
        guard ClaudePermissionApprovals.shared.pending[sessionID] == nil else { return false }
        if let held = heldOnlyInTerminalSessions {
            return held.contains(sessionID) && !isPlanApproval(prompt: prompt, choices: choices)
        }
        let monitor = ClaudeActivityMonitor.shared
        guard let resolution = monitor.resolutions[sessionID],
              case let .hook(event, notification) = resolution.source else { return false }
        return heldOnlyInTerminal(
            hookEvent: event, notification: notification, blocked: resolution.isBlocked,
            questionDeclared: monitor.attention[sessionID]?.dialogOccurrenceID != nil,
            prompt: prompt, choices: choices,
        )
    }

    static let terminalFallbackNotice = String(
        localized: """
        Fallback: Der Berechtigungsdialog wartet nur noch im Terminal (Hook abgelaufen). Bitte direkt in der \
        Kachel bestätigen – das Cockpit drückt keine Tasten.
        """,
        bundle: .main,
    )
}
