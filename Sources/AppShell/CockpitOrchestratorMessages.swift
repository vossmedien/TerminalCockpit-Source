import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

@MainActor
private enum CockpitOrchestratorMessageDelivery {
    static var activeRequestIDs = Set<String>()
}

extension CockpitRootView {
    func runOrchestratorMessageCycle(
        receipts: [OrchestratorMessageReceipt], externalNotes: Bool = false,
    ) async {
        guard isPrimaryWindow, didBootstrapWorkspace, !recoveryDecisionGate.holdsAutomaticWork,
              !CockpitRunningSessionMemory.isTerminating else { return }
        let store = OrchestratorMessageInbox(inbox: .standard)
        for receipt in receipts where [.queued, .sending, .unknown].contains(receipt.phase) {
            guard !ProjectLeadCampaignResultEnvelope.isResultMessage(receipt.request.message),
                  receipt.request.message.hasPrefix(ExternalSessionNote.prefix) == externalNotes else { continue }
            if receipt.request.message.hasPrefix(ExternalSessionNote.prefix) {
                await runExternalSessionNote(receipt, store: store)
                continue
            }
            guard let orchestration else {
                if receipt.phase == .queued {
                    await finishOrchestratorMessage(
                        receipt, phase: .failed, error: "ORCHESTRATOR_CONTROLLER_UNAVAILABLE", store: store,
                    )
                } else if receipt.phase == .sending {
                    await finishOrchestratorMessage(
                        receipt, phase: .unknown, error: "NATIVE_REPLY_UNCONFIRMED", store: store,
                    )
                }
                continue
            }
            if receipt.phase == .queued {
                scheduleOrchestratorMessageDelivery(receipt, controller: orchestration, store: store)
            } else {
                await reconcileOrchestratorMessage(receipt, controller: orchestration, store: store)
            }
        }
    }

    private func scheduleOrchestratorMessageDelivery(
        _ receipt: OrchestratorMessageReceipt, controller: OrchestrationController,
        store: OrchestratorMessageInbox,
    ) {
        let requestID = receipt.request.id
        // The coordinator is serial. Claim only one request at a time so a backlog cannot fill
        // its chat context or turn every durable receipt into an in-flight native turn at once.
        guard CockpitOrchestratorMessageDelivery.activeRequestIDs.isEmpty else { return }
        guard CockpitOrchestratorMessageDelivery.activeRequestIDs.insert(requestID).inserted else { return }
        Task { @MainActor in
            await deliverOrchestratorMessage(receipt, controller: controller, store: store)
            CockpitOrchestratorMessageDelivery.activeRequestIDs.remove(requestID)
        }
    }

    private func deliverOrchestratorMessage(
        _ receipt: OrchestratorMessageReceipt, controller: OrchestrationController,
        store: OrchestratorMessageInbox,
    ) async {
        guard await admitsOrchestratorMessage(receipt, controller: controller, store: store) else { return }
        guard controller.state.settings.enabled, controller.workAllowed(),
              let account = controller.state.settings.orchestratorAccountID,
              let thread = controller.coordinatorMessageThread,
              let id = UUID(uuidString: receipt.request.id) else { return }
        let request = receipt.request
        let informationThread = controller.informationAssessmentThread(requestID: id)
        let sourcePath = messageSourcePath(request)
        let text = Self.orchestratorAgentMessage(request)
        let claimed = await claimOrchestratorMessage(request, account: account, thread: thread, store: store)
        guard let claimed else { return }
        guard messageBindingIsCurrent(
            request, sourcePath: sourcePath, account: account, thread: thread, controller: controller,
        ) else {
            await finishOrchestratorMessage(claimed, phase: .failed, error: "BINDING_CHANGED", store: store)
            return
        }
        let provenance = Self.orchestratorReplyProvenance(request)
        let resolve = provenance == nil ? nil : agentResolution(for: request, text: text, id: id)
        let caller = UUID(uuidString: request.caller.sessionID).map(SessionID.init(rawValue:))
        let answer = await controller.sendChat(
            text, inReplyTo: id, requestID: id,
            actions: provenance == nil ? .all : resolve != nil ? .agentResolution : .readOnly,
            provenance: provenance, bindNativeTarget: true, executeActions: resolve,
            agentTargets: resolve == nil ? nil : caller.map(agentResolutionTargets(caller:)),
            evaluationWaitLimit: .seconds(60),
        )
        await settleOrchestratorMessageReply(
            answer, for: claimed, sourcePath: sourcePath, account: account, requestThread: thread,
            informationThread: informationThread, controller: controller, store: store,
        )
    }

    /// A confirmed Cockpit session's information may be forwarded to a lead, marked as such
    /// (`CockpitAgentResolution`); an external agent's stays read-only.
    private func agentResolution(
        for request: OrchestratorMessageRequest, text: String, id: UUID,
    ) -> (@MainActor ([OrchestratorAction]) async -> OrchestratorActionReceipt)? {
        guard let caller = UUID(uuidString: request.caller.sessionID).map(SessionID.init(rawValue:)) else {
            return nil
        }
        let label = workspaceSessions.first { $0.id == caller }
            .map { SessionDisplayName.label(for: $0, among: workspaceSessions) } ?? request.caller.sessionID
        return { actions in
            await CockpitAgentResolution.$caller.withValue(caller) {
                await performOrchestratorActions(
                    CockpitAgentResolution.marked(actions, from: label), origin: nil, request: text, requestID: id,
                )
            }
        }
    }

    private func settleOrchestratorMessageReply(
        _ answer: OrchestrationChatMessage?, for receipt: OrchestratorMessageReceipt,
        sourcePath: String?, account: AccountID, requestThread: String,
        informationThread: @escaping @MainActor (OrchestrationChatMessage?) -> String?,
        controller: OrchestrationController, store: OrchestratorMessageInbox,
    ) async {
        let request = receipt.request
        guard let requestID = UUID(uuidString: request.id) else { return }
        let sourceIsValid = await orchestratorMessageIsValid(receipt, store: store)
        // A missing reply cannot prevent coordination of already recorded, still-bound information.
        if sourceIsValid, let assessmentThread = informationThread(answer), messageBindingIsCurrent(
            request, sourcePath: sourcePath, account: account, thread: assessmentThread, controller: controller,
        ) {
            enqueueManagedMessageAssessment(request, requestID: requestID, controller: controller)
        }
        if let error = Self.orchestratorReplyFailure(answer: answer, sourceIsValid: sourceIsValid) {
            await finishOrchestratorMessage(receipt, phase: .unknown, error: error, store: store)
            return
        }
        let replyThread = Self.orchestratorReplyThread(
            answer, account: account, requestThread: requestThread, requestID: requestID,
            provenance: Self.orchestratorReplyProvenance(request),
        )
        let preDispatchRejection = answer.map {
            Self.preDispatchRejectionMatchesClaimedTarget(
                $0, account: account, requestThread: requestThread, requestID: requestID,
            )
        } ?? false
        guard let replyThread,
              messageBindingIsCurrent(
                  request, sourcePath: sourcePath, account: account, thread: replyThread, controller: controller,
                  acceptsChangedCoordinatorThread: preDispatchRejection,
              ) else {
            await finishOrchestratorMessage(receipt, phase: .unknown, error: "TARGET_CHANGED", store: store)
            return
        }
        await finishOrchestratorMessage(
            receipt, phase: answer.map { $0.outcome == .failed ? .failed : .answered } ?? .unknown,
            answer: answer, targetThreadID: replyThread,
            error: answer == nil ? "NATIVE_REPLY_UNCONFIRMED" : nil, store: store,
        )
    }

    private func enqueueManagedMessageAssessment(
        _ request: OrchestratorMessageRequest, requestID: UUID, controller: OrchestrationController,
    ) {
        guard request.caller.isManaged, let source = UUID(uuidString: request.caller.sessionID),
              let context = controller.currentContext(forSession: SessionID(rawValue: source)),
              context.identity.accountID.rawValue.uuidString.lowercased() == request.caller.accountID,
              context.identity.threadID == request.caller.threadID,
              context.workingDirectory.standardizedFileURL.resolvingSymlinksInPath().path == request.caller.cwd,
              Self.mayScheduleManagedInformationAssessment(
                  sourceIsRunning: runtimeStore.runtime(for: context.identity.sessionID)?.lifecycle.isRunning == true,
              ),
              controller.chatMessages.contains(where: {
                  $0.id == requestID && $0.role == .user && $0.provenance == .externalAgentInformation
              }) else { return }
        controller.enqueueInformationAssessment(sessionIDs: [context.identity.sessionID], matching: context.identity)
    }

    private func admitsOrchestratorMessage(
        _ receipt: OrchestratorMessageReceipt, controller: OrchestrationController,
        store: OrchestratorMessageInbox,
    ) async -> Bool {
        if let blocker = ClaudeCoordinatorAccount.orchestratorMessageBlocker(controller) {
            await finishOrchestratorMessage(receipt, phase: .failed, error: blocker, store: store)
            return false
        }
        guard await Task.detached(priority: .utility, operation: { store.canValidateCallers }).value else {
            return false
        }
        guard receipt.phase == .queued, await orchestratorMessageIsValid(receipt, store: store) else {
            await finishOrchestratorMessage(
                receipt, phase: .failed, error: "SOURCE_OR_PAYLOAD_UNAVAILABLE", store: store,
            )
            return false
        }
        return true
    }

    private func orchestratorMessageIsValid(
        _ receipt: OrchestratorMessageReceipt, store: OrchestratorMessageInbox,
    ) async -> Bool {
        let request = receipt.request
        let current = await Task.detached(priority: .utility) {
            try? store.caller(
                accountID: request.caller.accountID,
                sessionID: request.caller.sessionID,
                threadID: request.caller.threadID,
                cwd: request.caller.cwd,
            )
        }.value
        return Self.orchestratorMessageIsValid(receipt, current: current)
    }

    /// Information is durably queued, not a timed action grant. Revalidate its source when claimed
    /// and after the native reply; time spent behind another message must not discard an owner handback.
    static func orchestratorMessageIsValid(
        _ receipt: OrchestratorMessageReceipt, current: OrchestratorMessageCaller?,
    ) -> Bool {
        current == receipt.request.caller
            && receipt.request.formattedMessage.count <= OrchestrationChatMessage.maximumTextLength
    }

    private func claimOrchestratorMessage(
        _ request: OrchestratorMessageRequest, account: AccountID, thread: String, store: OrchestratorMessageInbox,
    ) async -> OrchestratorMessageReceipt? {
        await Task.detached(priority: .utility) {
            try? store.transition(
                id: request.id, expected: .queued, to: .sending, nativeChatID: request.id,
                targetAccountID: account.rawValue.uuidString, targetThreadID: thread,
            )
        }.value
    }

    private func reconcileOrchestratorMessage(
        _ receipt: OrchestratorMessageReceipt, controller: OrchestrationController,
        store: OrchestratorMessageInbox,
    ) async {
        guard let id = UUID(uuidString: receipt.request.id) else { return }
        let deliveryIsActive = CockpitOrchestratorMessageDelivery.activeRequestIDs.contains(receipt.request.id)
        // Active delivery owns settlement; do not race its captured .sending phase during native reply publication.
        guard !deliveryIsActive else { return }
        if let reply = controller.chatMessages.last(where: { $0.role == .coordinator && $0.inReplyTo == id }) {
            if let target = Self.reconciledOrchestratorReplyTarget(
                reply, receipt: receipt,
                currentAccount: controller.state.settings.orchestratorAccountID,
                currentThread: controller.coordinatorMessageThread,
                requestID: id,
            ),
                await orchestratorMessageIsValid(receipt, store: store),
                messageBindingIsCurrent(
                    receipt.request, sourcePath: messageSourcePath(receipt.request),
                    account: target.account, thread: target.thread, controller: controller,
                ) {
                await finishOrchestratorMessage(
                    receipt, phase: reply.outcome == .failed ? .failed : .answered,
                    answer: reply, targetThreadID: target.thread, store: store,
                )
            } else if Self.mayConcludeMissingOrchestratorReply(receipt, deliveryIsActive: deliveryIsActive) {
                await finishOrchestratorMessage(receipt, phase: .unknown, error: "TARGET_CHANGED", store: store)
            }
            return
        }
        guard receipt.targetAccountID?.lowercased()
            == controller.state.settings.orchestratorAccountID?.rawValue.uuidString.lowercased(),
            receipt.targetThreadID == controller.coordinatorMessageThread else {
            if Self.mayConcludeMissingOrchestratorReply(receipt, deliveryIsActive: deliveryIsActive) {
                await finishOrchestratorMessage(receipt, phase: .unknown, error: "TARGET_CHANGED", store: store)
            }
            return
        }
        if Self.mayConcludeMissingOrchestratorReply(receipt, deliveryIsActive: deliveryIsActive) {
            // The app lost the response between durable claim and completion. Never resend this identity.
            await finishOrchestratorMessage(receipt, phase: .unknown, error: "NATIVE_REPLY_UNCONFIRMED", store: store)
        }
    }

    private func finishOrchestratorMessage(
        _ receipt: OrchestratorMessageReceipt, phase: OrchestratorMessagePhase,
        answer: OrchestrationChatMessage? = nil, targetThreadID: String? = nil,
        error: String? = nil, store: OrchestratorMessageInbox,
    ) async {
        let written = await Task.detached(priority: .utility) {
            try? store.transition(
                id: receipt.request.id,
                expected: receipt.phase,
                to: phase,
                nativeChatID: answer?.id.uuidString,
                targetThreadID: targetThreadID,
                answer: answer?.text,
                error: error,
            )
        }.value
        if written == nil {
            CockpitOrchestrationLog.logger.error("orchestrator message receipt update failed")
        }
    }
}
