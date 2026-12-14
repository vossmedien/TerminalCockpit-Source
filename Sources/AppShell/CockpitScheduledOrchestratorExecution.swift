import AutomationDomain
import CoreDomain
import Foundation
import OrchestrationFeature
import SchedulingFeature

@MainActor
enum CockpitScheduledOrchestratorExecution {
    static func requestID(_ run: ScheduledRun) -> UUID {
        ScheduledOrchestratorInstruction.requestID(for: run)
    }

    static func refusal(
        _ actions: [OrchestratorAction], run: ScheduledRun?, hasGrant: Bool,
    ) -> OrchestratorActionReceipt? {
        guard let run else { return nil }
        guard hasGrant, actions.allSatisfy({ hasBoundEffect($0, run: run) }) else {
            return .init(
                text: "Mindestens eine geplante Aktion ist derzeit nicht ausführbar. "
                    + "Keine Aktion dieser Antwort wurde ausgeführt.", failed: true,
            )
        }
        return nil
    }

    static func requireProject(_ projectID: ProjectID?, run: ScheduledRun?) throws {
        guard let run else { return }
        guard case let .orchestrator(allowedProject) = run.actionSnapshot.target,
              allowedProject == nil || allowedProject == projectID else {
            throw NativeControlError("Die Aktion liegt außerhalb des ursprünglichen Terminprojekts.")
        }
    }

    /// Delayed controls stay closed until their existing consumers carry the original run grant.
    static func hasBoundEffect(_ action: OrchestratorAction, run: ScheduledRun) -> Bool {
        guard case let .orchestrator(projectID) = run.actionSnapshot.target else { return false }
        switch action.kind {
        case .startSession, .startChat, .setGoal, .sendMessage:
            return true
        case .createProject, .setFallbackGroup, .setAccountReserve, .setJev:
            return projectID == nil
        case .pauseSession, .resumeGoal, .switchModel:
            return action.session.flatMap(UUID.init(uuidString:)) != nil
        case .projectTask, .switchRuntime, .switchAccount,
             .closeTile, .endGoal, .migrateClaude, .reopenSession, .readMail:
            return false
        }
    }

    static func text(_ run: ScheduledRun, legacyMail: Bool = false, fenceID: String? = nil) throws -> String {
        let text = try CockpitAutomationPayload.scheduled(run, legacyMail: legacyMail, fenceID: fenceID).text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= NativeInstructionRecord.maximumTextBytes else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        return text
    }

    static func result(_ run: ScheduledRun, messages: [OrchestrationChatMessage], pending: Bool) throws
        -> ScheduledDelivery {
        let id = requestID(run)
        guard let request = messages.first(where: { $0.id == id }), request.role == .user,
              try (CockpitRelayFence.storedIDs(in: request.text).map { try text(run, fenceID: $0) }
                  + [text(run, legacyMail: true)]).contains(request.text),
              request.inReplyTo == id, request.provenance == nil,
              let target = request.nativeReplyBinding,
              target.requestThreadID?.isEmpty == false, target.threadID == target.requestThreadID,
              run.actionSnapshot.execution.accountID.map({ $0 == target.accountID }) ?? true else {
            return .unknown("Die dauerhafte Orchestratoranfrage ist nicht eindeutig belegt; kein erneuter Versand.")
        }
        guard let answer = messages.last(where: { $0.role == .coordinator && $0.inReplyTo == id }),
              answer.provenance == nil, let binding = answer.nativeReplyBinding,
              binding.accountID == target.accountID, binding.requestThreadID == target.requestThreadID,
              !binding.threadID.isEmpty else {
            return pending ? .working(receiptID: id.uuidString)
                : .unknown(
                    "Die native Orchestratorantwort ist noch ungeklärt; kein erneuter Versand.",
                    receiptID: id.uuidString,
                )
        }
        return answer.outcome == .failed ? .failed(answer.text)
            : .resultSubmitted(receiptID: id.uuidString, detail: answer.text)
    }
}

extension CockpitRootView {
    func scheduledOrchestratorReadiness(
        _ action: ScheduledAction, _ run: ScheduledRun, checkingBusy: Bool = true,
    ) -> ScheduledReadiness {
        guard let controller = orchestration, controller.state.settings.enabled, controller.workAllowed(),
              let account = controller.state.settings.orchestratorAccountID,
              controller.state.settings.orchestratorThreadID?.isEmpty == false else {
            return .wait("Der native Orchestrator ist noch nicht verbunden.")
        }
        let selection = controller.state.settings.modelStrategy.selection
        let provider = selection?.effectiveProvider == .claudeCode ? "claude" : "codex"
        guard action.execution.accountID.map({ $0 == account }) ?? true,
              action.execution.provider.map({ $0 == provider }) ?? true else {
            return .reject("Der gespeicherte Account oder Anbieter passt nicht zum Orchestrator.")
        }
        guard action.execution.model.map({ $0 == selection?.model }) ?? true,
              action.execution.reasoningEffort.map({ $0 == selection?.reasoningEffort }) ?? true else {
            return .wait("Der Orchestrator verwendet noch eine andere Modellkonfiguration.")
        }
        if CockpitAccountWorkReserve.shared.blocked[account] != nil {
            return .wait("Die Accountreserve erlaubt aktuell keine geplante Arbeit.")
        }
        if checkingBusy, controller.isEvaluating || controller.queuedChatCount > 0 {
            return .wait("Der Orchestrator arbeitet; der Termin wartet im Zustellungsfenster.")
        }
        do { _ = try CockpitScheduledOrchestratorExecution.text(run) }
        catch { return .reject("Der vollständige Auftrag überschreitet den nativen Zustellungsumfang.") }
        return .ready
    }

    func deliverScheduledOrchestrator(_ action: ScheduledAction, _ run: ScheduledRun) async -> ScheduledDelivery {
        guard let controller = orchestration else {
            return .unknown("Der gebundene Orchestrator fehlt; kein erneuter Versand.")
        }
        do {
            let id = CockpitScheduledOrchestratorExecution.requestID(run)
            if controller.chatMessages.contains(where: { $0.id == id }) {
                let parent = try CockpitScheduledOrchestratorExecution.result(
                    run, messages: controller.chatMessages, pending: controller.hasChatRequest(id),
                )
                return await reconcileScheduledGoalResumeChildren(run, parent: parent)
            }
            let text = try CockpitScheduledOrchestratorExecution.text(run)
            let authorize = try scheduledOrchestratorAuthorization(action, run, controller: controller)
            _ = await controller.sendChat(
                text, inReplyTo: id, requestID: id, actions: .all, bindNativeTarget: true, authorize: authorize,
                executeActions: { actions in
                    do { try await authorize() }
                    catch { return .init(
                        text: "Der Zeitplan ist nicht mehr freigegeben; keine Aktion ausgeführt.",
                        failed: true,
                    ) }
                    return await performOrchestratorActions(
                        actions, origin: nil, userDirected: true, request: text, requestID: id,
                        scheduledRun: run, authorize: authorize,
                    )
                },
            )
            let parent = try CockpitScheduledOrchestratorExecution.result(
                run, messages: controller.chatMessages, pending: controller.hasChatRequest(id),
            )
            return await reconcileScheduledGoalResumeChildren(run, parent: parent)
        } catch { return .unknown("Orchestratorzustellung ist ungeklärt; kein erneuter Versand.") }
    }

    private func scheduledOrchestratorAuthorization(
        _ action: ScheduledAction, _ run: ScheduledRun, controller: OrchestrationController,
    ) throws -> @Sendable () async throws -> Void {
        guard let account = controller.state.settings.orchestratorAccountID else { throw SessionInputNotWanted() }
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let configuration = controller.state.settings.modelStrategy.selection
        return { @MainActor in
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard let scheduling = automation?.scheduling, isPrimaryWindow, didBootstrapWorkspace,
                  !CockpitRunningSessionMemory.isTerminating,
                  !CockpitRunningSessionMemory.isOrchestrationPausedByUser,
                  !CockpitStopScope.pauses(action.target, latch: .shared),
                  controller.state.settings.orchestratorAccountID == account,
                  controller.state.settings.modelStrategy.selection == configuration,
                  controller.state.settings.enabled, controller.workAllowed(), controller.isPaused == false,
                  controller.state.settings.mode == .steer else { throw SessionInputNotWanted() }
            guard case .ready = scheduledOrchestratorReadiness(action, run, checkingBusy: false) else {
                throw SessionInputNotWanted()
            }
            try CockpitAccountWorkReserve.shared.requireWork(account)
            try await scheduling.requireRunExecutionAuthorization(run)
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try CockpitAccountWorkReserve.shared.requireWork(account)
            guard !CockpitStopScope.pauses(action.target, latch: .shared),
                  controller.state.settings.orchestratorAccountID == account,
                  controller.state.settings.modelStrategy.selection == configuration,
                  controller.state.settings.enabled, controller.state.settings.mode == .steer,
                  controller.workAllowed(), controller.isPaused == false else { throw SessionInputNotWanted() }
        }
    }

    func reconcileScheduledOrchestrator(_ run: ScheduledRun) async -> ScheduledDelivery {
        guard let controller = orchestration else {
            return .unknown("Der gespeicherte Orchestratorverlauf ist noch nicht verbunden.")
        }
        do {
            let parent = try CockpitScheduledOrchestratorExecution.result(
                run, messages: controller.chatMessages,
                pending: controller.hasChatRequest(CockpitScheduledOrchestratorExecution.requestID(run)),
            )
            return await reconcileScheduledGoalResumeChildren(run, parent: parent)
        } catch { return .unknown("Der gespeicherte Orchestratorauftrag ist nicht eindeutig lesbar.") }
    }
}

extension CockpitRootView {
    func requireScheduledNativeControl(_ action: OrchestratorAction, context: ActionContext?) throws {
        guard context?.scheduledRun != nil else { return }
        guard [.setFallbackGroup, .setAccountReserve, .pauseSession, .resumeGoal, .switchModel].contains(action.kind),
              context?.authorizeEffect != nil else {
            throw NativeControlError(
                "Diese geplante Steueraktion ist noch nicht ausführbar; keine Steuerung ausgelöst.",
            )
        }
        if [.setFallbackGroup, .setAccountReserve].contains(action.kind) {
            try CockpitScheduledOrchestratorExecution.requireProject(nil, run: context?.scheduledRun)
        }
    }
}
