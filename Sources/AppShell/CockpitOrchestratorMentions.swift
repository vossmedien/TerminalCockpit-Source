import CoreDomain
import Foundation
import OrchestrationFeature

/// Receives inputs that address the coordinator; set by the main window.
@MainActor
enum CockpitOrchestratorMentions {
    static var handler: ((SessionID, SessionOrchestratorMention) -> Void)?
    static var rejectionHandler: ((String) -> Void)?
    static var submitRestriction: ((SessionID, String) -> String?)?
    static var captureProjectLead: ((SessionID) -> (ProjectLeadBinding, RuntimeSwitchSourceBinding)?)?
    static var didRecover = false
    /// Requests being answered right now; the restart recovery leaves them alone.
    static var answering = Set<UUID>()
    /// Only requests older than this process can have been lost by a restart.
    static let processStart = Date()
}

extension WorkspaceSessionRuntime {
    /// Called on Return in this session's terminal: an input with "@orchestrator" is taken out of
    /// the terminal and handed to the coordinator instead of reaching the process as typed.
    /// `typed` is what was typed since the last Return. Claude or Codex may not have drawn fast
    /// typing yet; when the keys hold a mention, the Return waits for the input line to catch up.
    func routeOrchestratorMention(typed: String) -> Bool {
        guard let originalHandler = CockpitOrchestratorMentions.handler, lifecycle.isRunning else { return false }
        let captured = CockpitOrchestratorMentions.captureProjectLead?(sessionID)
        let handler: (SessionID, SessionOrchestratorMention) -> Void = { id, parsed in
            var mention = parsed
            if mention.recipient == .projectLead {
                mention.projectLeadBinding = captured?.0
                mention.sourceBinding = captured?.1
            }
            originalHandler(id, mention)
        }
        let screen = lifecycle.liveTypedScreenText
        if let routed = routePastedOrchestratorMention(screen: screen, typed: typed, handler: handler) {
            return routed
        }
        // Only a mention the user typed takes the Return (and clears the input); an "@o" in text on
        // screen the user did not type reaches the process as it is.
        if SessionOrchestratorMention.parse(screen: screen) != nil,
           let mention = SessionOrchestratorMention.resolve(screen: screen, typed: typed) {
            guard mention.typedByUser else { return false }
            handler(sessionID, mention)
            return true
        }
        // From the keys alone: the mention and exactly the characters typed from it on.
        guard let typedMention = SessionOrchestratorMention.resolve(screen: "", typed: typed),
              typedMention.typedByUser, SessionOrchestratorMention.input(in: screen) != nil
        else { return false }
        let lifecycle = lifecycle
        let sessionID = sessionID
        Task { @MainActor in
            for _ in 0 ..< 20 {
                try? await Task.sleep(for: .milliseconds(100))
                if let mention = SessionOrchestratorMention.resolve(
                    screen: lifecycle.liveTypedScreenText, typed: typed,
                ), mention.typedByUser,
                SessionOrchestratorMention.parse(screen: lifecycle.liveTypedScreenText) != nil {
                    handler(sessionID, mention)
                    return
                }
            }
            CockpitOrchestrationLog.logger.notice("mention taken from the typed keys")
            handler(sessionID, typedMention)
        }
        return true
    }
}

extension CockpitRootView {
    func installOrchestratorMentions() {
        CockpitOrchestratorMentions.handler = { sessionID, mention in
            if mention.recipient == .projectLead {
                handleProjectLeadMention(sessionID: sessionID, mention: mention)
            } else {
                handleOrchestratorMention(sessionID: sessionID, mention: mention)
            }
        }
        CockpitOrchestratorMentions.submitRestriction = { sessionID, typed in
            projectLeadMentionRestriction(sessionID: sessionID, typed: typed)
        }
        CockpitOrchestratorMentions.captureProjectLead = { sessionID in
            guard let source = workspaceSessions.first(where: { $0.id == sessionID }),
                  let binding = orchestration?.projectLead(for: source.projectID) else { return nil }
            return (binding, RuntimeSwitchSourceBinding(source))
        }
        CockpitOrchestratorMentions.rejectionHandler = { message in
            projectNotice = ProjectNotice(title: String(localized: "An den Orchestrator"), message: message)
        }
    }

    /// Clears the typed input, sends the session's own part when the user typed it, and asks the
    /// coordinator for its part. Its reply is recorded with what the Cockpit does about it; goal and
    /// message follow once the tile's input is free, each with its own note in the chat.
    private func handleOrchestratorMention(sessionID: SessionID, mention: SessionOrchestratorMention) {
        guard let session = workspaceSessions.first(where: { $0.id == sessionID }),
              let lifecycle = runtimeStore.runtime(for: sessionID)?.lifecycle
        else { return }
        let hasSessionPart = !mention.sessionPart.isEmpty
        CockpitOrchestrationLog.logger.notice(
            "mention from \(session.project, privacy: .public), session part \(hasSessionPart, privacy: .public)",
        )
        // Backspace takes out exactly what was typed from "@o" on; the words before it stay in the
        // input, nothing is erased and typed again. Ctrl+C would interrupt a turn.
        if !mention.inputAlreadyCleared {
            try? lifecycle.send(Data(repeating: 0x7F, count: mention.typedTail ?? 0))
        }
        if hasSessionPart {
            // The user's own words before the mention go to the session as they meant to.
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                try? lifecycle.send(Data("\r".utf8))
            }
        }
        let kept = String(
            localized: "Der Text vor @o blieb in der Eingabe; mit Return schickst du ihn ab.", bundle: .main,
        )
        projectNotice = ProjectNotice(
            title: String(localized: "An den Orchestrator", bundle: .main),
            message: mention.keepsUntypedText ? mention.orchestratorPart + "\n\n" + kept : mention.orchestratorPart,
        )
        Task {
            await answerMention(
                mention.orchestratorPart, fullText: mention.fullText, from: session, userDirected: mention.typedByUser,
            )
        }
    }

    /// Asks the coordinator and records its reply with the receipts; `requestID` names a request
    /// already in the chat (one answered again after a restart).
    func answerMention(
        _ request: String, fullText: String, from session: WorkspaceSession, userDirected: Bool,
        requestID: UUID? = nil,
    ) async {
        guard let orchestration else { return }
        let id = requestID ?? UUID()
        guard CockpitOrchestratorMentions.answering.insert(id).inserted else { return }
        defer { CockpitOrchestratorMentions.answering.remove(id) }
        let title = isChat(session) ? "Chat „\(session.session)“" : "\(session.project) · \(session.session)"
        let result = await orchestration.answerSessionRequest(
            sessionID: session.id, sessionTitle: title, request: request, fullMessage: fullText,
            recordsUser: requestID == nil, recordsReply: false, requestID: id,
        )
        guard !result.failed else { return }
        let receipt = await applySessionRequestResult(
            result, to: session, userDirected: userDirected, request: request, requestID: id,
        )
        let text = OrchestrationController.chatReplyText(result.answer, receipt: receipt)
        orchestration.recordSessionReply(
            text, requestID: id, sessionID: session.id, sessionTitle: title, failed: receipt.failed,
        )
        projectNotice = ProjectNotice(
            title: String(localized: "Orchestrator", bundle: .main),
            message: receipt.failed
                ? String(localized: "Die Antwort und Details stehen im Chat.", bundle: .main) : result.answer,
            actionFailed: receipt.failed,
            openChat: { showsQuickChat = true },
        )
    }

    /// Goal and message go to the tile once its input is free (their outcome follows in the
    /// chat); the actions run now. The receipt says what was started, never that it arrived.
    @discardableResult
    func applySessionRequestResult(
        _ result: OrchestrationSessionRequestResult,
        to session: WorkspaceSession,
        userDirected: Bool = false,
        request: String? = nil,
        requestID: UUID? = nil,
    ) async -> OrchestratorActionReceipt {
        let summary = "goal \(result.goal != nil) message \(result.message != nil)"
        CockpitOrchestrationLog.logger
            .notice("mention answered for \(session.project, privacy: .public): \(summary, privacy: .public)")
        let label = SessionDisplayName.label(for: session, among: workspaceSessions)
        let inputs = admittedInputs(result, to: session, userDirected: userDirected)
        var lines = inputs.refused ? [CockpitChats.outwardStepRefusal] : []
        if inputs.goal != nil {
            lines.append(String(
                localized: "Ziel für \(label): wird eingegeben, sobald die Eingabe frei ist.", bundle: .main,
            ))
        }
        if inputs.message != nil {
            lines.append(String(
                localized: "Nachricht für \(label): wird eingegeben, sobald die Eingabe frei ist.", bundle: .main,
            ))
        }
        // One after the other, goal first: two inputs typed at once end up in one line.
        Task {
            if let goal = inputs.goal {
                await deliverSessionInput(goal, kind: .goal, to: session)
            }
            if let message = inputs.message {
                await deliverSessionInput(message, kind: .message, to: session)
            }
        }
        if !userDirected, !result.actions.isEmpty {
            CockpitOrchestrationLog.logger.notice("mention actions without typed keys run as the session's request")
        }
        var failed = inputs.refused
        if !result.actions.isEmpty {
            let receipt = await performOrchestratorActions(
                result.actions, origin: session.id, userDirected: userDirected, request: request, requestID: requestID,
            )
            lines.append(receipt.text)
            failed = failed || receipt.failed
        }
        return .init(text: lines.joined(separator: "\n"), failed: failed)
    }

    /// "@o" requests the last run took but never answered (the Cockpit quit meanwhile): recent
    /// ones are answered now, older ones are reported as lost. Their tiles need a moment to run.
    func recoverOpenMentions() async {
        guard !CockpitOrchestratorMentions.didRecover else { return }
        CockpitOrchestratorMentions.didRecover = true
        _ = CockpitOrchestratorMentions.processStart
        try? await Task.sleep(for: .seconds(45))
        guard let orchestration else { return }
        // Requests of this run are answered by their own task, even when that takes long.
        let open = orchestration.openSessionRequests()
        let earlier = { (message: OrchestrationChatMessage) in
            message.createdAt < CockpitOrchestratorMentions.processStart
                && !CockpitOrchestratorMentions.answering.contains(message.id)
        }
        open.lost.filter(earlier).forEach(orchestration.reportLostSessionRequest)
        for message in open.recent.filter(earlier) {
            guard let session = workspaceSessions.first(where: { $0.id == message.originSessionID }),
                  runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
            else {
                orchestration.reportLostSessionRequest(message)
                continue
            }
            CockpitOrchestrationLog.logger.notice("answering a mention from before the restart")
            let request = OrchestrationController.requestText(of: message)
            // Whether the user typed it is unknown now: it runs with a session's own authority.
            await answerMention(request, fullText: request, from: session, userDirected: false, requestID: message.id)
        }
    }
}
