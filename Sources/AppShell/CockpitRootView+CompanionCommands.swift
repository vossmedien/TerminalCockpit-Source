import CompanionAPI
import CompanionFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import VoiceConversationAPI

extension CockpitRootView {
    /// Carries out a validated iPhone command through the same paths the Mac's own buttons use.
    func executeCompanion(
        _ command: CompanionCommand,
        execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        CockpitOrchestrationLog.logger.notice("companion command \(command.action.rawValue, privacy: .public)")
        return await CompanionSyncCoordinator.forWindow(windowRegistry).execute(
            command, execution: execution, dispatch: companionCommandDispatch(),
        )
    }

    func companionCommandDispatch() -> CompanionSyncCoordinator.CommandDispatch {
        .init(
            makeExecution: { try companionExecution($0) },
            permitsCommandNow: { permitsCompanionCommandNow($0) },
            updateInbox: { await updateInboxFromCompanion($0, execution: $1) },
            historyCommand: { await executeCompanionHistoryCommand($0, execution: $1) },
            boardCommand: { await executeBoardCommand($0, execution: $1) },
            answerQuestion: { await answerFromCompanion($0, text: $1, decision: $2, execution: $3) },
            sessionCommand: { await executeSessionCommand($0, text: $1, execution: $2) },
            orchestrationCommand: { await executeOrchestrationCommand($0, text: $1, execution: $2) },
            newSession: { await newSessionFromCompanion($0, execution: $1) },
            chooseOption: { await chooseFromCompanion($0, number: $1, page: $2, execution: $3) },
            executeVoice: { await executeCompanionVoice($0) },
            executeBound: { await executeOriginalBoundCompanionCommand($0) },
        )
    }

    /// A terminal option chosen on the iPhone is pressed like a click on the Mac's card: only while
    /// the terminal still shows that very list, so a changed dialog takes no key from an old card.
    private func chooseFromCompanion(
        _ command: CompanionCommand, number: Int?, page: String?, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard execution.isCurrent, let number, let question = companionAnsweredQuestion(command, page: page) else {
            explain(command.commandID, Self.questionGone)
            return .alreadyProcessed
        }
        guard command.sessionID == nil || command.sessionID == question.sessionID.rawValue else { return .targetGone }
        if case .codexAsync = question.route {
            guard page == nil, number > 0,
                  question.nativeOptions.indices.contains(number - 1) else { return .malformed }
            return await deliverQuestionConfirmed(
                question, text: question.nativeOptions[number - 1], recordAsUser: true, actionID: command.commandID,
                stillCurrent: { execution.isCurrent }, execution: execution,
            ) ? nil : verdict(for: command.commandID)
        }
        guard let choice = question.choices.first(where: { $0.number == number }) else { return .malformed }
        // TC#331: a bound project lead's choice button goes through its input journal, never terminal keys.
        if routesChoiceToLeadJournal(question, choice) {
            return await deliverQuestionConfirmed(
                question, text: Self.leadChoiceText(choice), recordAsUser: true, actionID: command.commandID,
                stillCurrent: { execution.isCurrent }, execution: execution,
            ) ? nil : verdict(for: command.commandID)
        }
        guard let runtime = runtimeStore.runtime(for: question.sessionID), runtime.lifecycle.isRunning else {
            explain(command.commandID, String(localized: "Die Session läuft nicht mehr.", bundle: .main))
            return .targetGone
        }
        let screen = runtime.lifecycle.liveScreenText
        let onPage = page.map { TerminalChoicePage.samePage($0, screen: screen, dialog: question.dialog) } ?? true
        guard onPage, TerminalChoiceParser.stillOffers(
            choice, from: question.choices, screen: screen, prompt: question.choicePrompt,
        ), execution.isCurrent, chooseInTerminalIfOffered(question, choice) else {
            explain(command.commandID, Self.pageChanged)
            return .targetGone
        }
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            refreshCodexScreenActivity()
            await publishQuestionsToCompanion()
        }
        return nil
    }

    private func executeSessionCommand(
        _ command: CompanionCommand, text _: String, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard execution.isCurrent, let session = companionTarget(command.sessionID) else { return .targetGone }
        switch command.action {
        case .instructSession:
            guard companionInstructionTargetIsCurrent(command, session: session) else { return .targetGone }
            guard let text = await companionTextWithImage(command, execution: execution) else { return .failed }
            return await instructFromCompanion(session, text: text, commandID: command.commandID, execution: execution)
        case .pauseSession:
            return await pauseFromCompanion(session, execution: execution)
        default:
            return await resumeFromCompanion(session, execution: execution)
        }
    }

    private func executeOrchestrationCommand(
        _ command: CompanionCommand, text: String, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard execution.isCurrent, let orchestration else { return .targetGone }
        switch command.action {
        case .chat:
            return await prepareCompanionChat(command, text: text, orchestration: orchestration, execution: execution)
        case .pauseOrchestration:
            CockpitRunningSessionMemory.recordExplicitOrchestrationPause()
            await orchestration.pause()
            guard orchestration.isPaused else { return .failed }
        case .resumeOrchestration:
            await resumeOrchestration(stillWanted: { execution.isCurrent })
            guard !orchestration.isPaused else { return .failed }
        default:
            return await setModeFromCompanion(text, execution: execution)
        }
        return nil
    }

    private func prepareCompanionChat(
        _ command: CompanionCommand, text: String, orchestration: OrchestrationController,
        execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        var text = text
        guard execution.isCurrent, orchestration.state.settings.enabled else { return .targetGone }
        if let image = command.imageData {
            let inbox = CompanionImageInbox.standard
            let commandID = command.commandID
            guard let file = try? await Task.detached(operation: {
                try inbox.store(image, commandID: commandID)
            }).value else { return .failed }
            guard execution.isCurrent else { return .notPermitted }
            text = CompanionImageInbox.chatText(text, image: file)
        }
        return await chatFromCompanion(
            text, commandID: command.commandID, sessionID: command.sessionID, orchestration: orchestration,
            execution: execution,
        )
    }

    private func chatFromCompanion(
        _ text: String, commandID: UUID, sessionID: UUID?, orchestration: OrchestrationController,
        execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        guard execution.isCurrent, orchestration.state.settings.enabled else { return .targetGone }
        guard let admitted = try? execution.admitted() else { return .notPermitted }
        let actions: OrchestratorChatActions = CockpitCompanion.shared.level >= .steer ? .all : .readOnly
        let asking = sessionID.map { SessionID(rawValue: $0) }
        guard let reply = await orchestration.sendChat(
            text, inReplyTo: commandID, requestID: commandID, actions: actions, userQuestion: true,
            authorize: admitted.authorize,
            executeActions: {
                CockpitCompanion.shared.bridge.noteActionsStarted(of: commandID)
                return await performCompanionChatActions($0, asking: asking, request: text, execution: admitted)
            },
        ) else { return .failed }
        if reply.outcome == .failed, !orchestration.takeActionFailure(reply.id) {
            explain(commandID, reply.text)
            return .failed
        }
        return nil
    }

    func syncCompanionBridge(_ companion: CockpitCompanion, snapshot: CompanionMacSnapshot) async {
        await CompanionSyncCoordinator.forWindow(windowRegistry).syncBridge(
            dependencies: companionSyncDependencies(for: companion),
            snapshot: snapshot,
        )
    }

    @discardableResult
    func companionReceive() async -> Bool {
        await CompanionSyncCoordinator.forWindow(windowRegistry).receive(
            dependencies: companionSyncDependencies(),
        )
    }

    private func executeCompanionVoice(_ request: VoiceBackendRequest) async -> VoiceBackendReply {
        do {
            return try await executeVoice(request, fromPhone: true, execution: companionVoiceExecution(
                request.id, targetID: request.targetSessionID,
            ))
        } catch {
            return .init(request: request, status: .rejected, text: "Die Gerätefreigabe ist nicht mehr gültig.")
        }
    }

    func noteInterruptedCompanionChats(_ bridge: CompanionBridge) async {
        guard let orchestration else { return }
        for (id, status) in bridge.interruptedChats() {
            guard await orchestration.noteInterruptedChatRequest(id, text: status) else { return }
            bridge.noteInterruption(of: id)
            CockpitOrchestrationLog.logger.notice(
                "companion chat \(id.uuidString, privacy: .public) closed after restart",
            )
        }
    }

    private func companionTarget(_ id: UUID?) -> WorkspaceSession? {
        id.flatMap { id in workspaceSessions.first { $0.id.rawValue == id } }
    }

    private func answerFromCompanion(
        _ command: CompanionCommand, text: String, decision: Bool, execution: CockpitCompanionExecution,
    ) async -> CompanionCommandResult.Reason? {
        let admitted = (try? execution.admitted()) ?? execution
        guard let question = companionAnsweredQuestion(command, page: command.pageKey) else {
            return await closedCompanionQuestionAnswer(command, text: text, decision: decision, execution: admitted)
        }
        switch question.route {
        case .openOnly:
            guard !decision, question.freeTextChoice != nil || question.choices.isEmpty else { return .malformed }
            if let page = command.pageKey, !question.choices.isEmpty, !TerminalChoicePage.samePage(
                page, currentPrompt: question.choicePrompt, options: question.choices, dialog: question.dialog,
            ) {
                explain(command.commandID, Self.pageChanged)
                return .targetGone
            }
        case .delegation:
            break
        default:
            if decision {
                return .malformed
            }
        }
        guard let text = decision ? text : await companionTextWithImage(command, execution: execution, inline: true)
        else { return .failed }
        guard await deliverQuestionConfirmed(
            question, text: text, recordAsUser: true, actionID: command.commandID,
            stillCurrent: { execution.isCurrent }, execution: execution,
        ) else {
            return await undeliveredCompanionAnswer(command, text: text, decision: decision, execution: admitted)
        }
        return nil
    }
}
