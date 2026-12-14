import CoreDomain
import Foundation

extension OrchestrationController {
    func assessForChat(
        accountID: AccountID,
        generation expectedGeneration: Int,
        request: QueuedOrchestratorChatRequest,
    ) async throws -> OrchestrationChatMessage {
        // Bind after earlier turns rotate the thread. Keep the claimed thread on the receipt.
        let executionThreadID = state.settings.orchestratorThreadID
        try verifyChatTarget(request, replyThreadID: executionThreadID)
        // Actions track task generation. Agent information only tracks control changes.
        let bound = Self.chatBindsGeneration(request.actions)
            ? ChatRunGeneration(value: expectedGeneration, control: false)
            : ChatRunGeneration(value: controlGeneration, control: true)
        let selected = selectedChatTaskIDs(for: request)
        _ = await refresh(selected, generation: bound.control ? generation : expectedGeneration)
        if let refreshCockpitInventory {
            try verifyChatCanRun(accountID: accountID, generation: bound, requiresControlQuota: false)
            let identities = selected.compactMap { snapshots[$0]?.identity }
            let inventory = await refreshCockpitInventory(identities)
            try await requireRequestAuthorization(request.authorize)
            try verifyChatCanRun(accountID: accountID, generation: bound, requiresControlQuota: false)
            cockpitInventory = inventory
        }
        let selectedSet = Set(selected)
        let current = snapshots.filter { selectedSet.contains($0.key) }
        let revisions = chatRevisions(for: current)
        let prompt = try chatPrompt(for: request, snapshots: current)
        // Sent as ID, status and short goal only: a finding on them judges nothing (TC#155).
        let compact = request.isTaskFirstStart ? [] : OrchestrationPrompt.compactTaskIDs(
            state.tasks, snapshots: current, explicit: directChatTaskIDs(for: request),
        )
        lastContextCharacters = prompt.count
        // Quota is checked at each chargeable boundary.
        try verifyChatCanRun(accountID: accountID, generation: bound, requiresControlQuota: false)
        try verifyChatTarget(request, replyThreadID: executionThreadID)
        let result = try await evaluateChat(
            prompt, accountID: accountID, selected: selected, generation: bound, request: request,
        )
        guard chatTurnMaySettle(request) else { throw CancellationError() }
        try await requireRequestAuthorization(request.authorize)
        try verifyChatCanRun(
            accountID: accountID,
            generation: bound,
            requiresControlQuota: !bound.permitsProviderEffect,
        )
        try verifyChatTarget(request, replyThreadID: result.threadID)
        return try await applyChatResult(
            result, accountID: accountID, request: request, snapshots: current,
            revisions: revisions.filter { !compact.contains($0.key) },
        )
    }

    private func selectedChatTaskIDs(for request: QueuedOrchestratorChatRequest) -> [OrchestrationTaskID] {
        if request.isTaskFirstStart {
            return []
        }
        // Avoid expiring Companion authority on unrelated reads. Scheduled tasks keep their context.
        let referencesOnly = request.message.provenance == .externalAgentInformation
            || (request.authorize != nil && request.nativeTarget == nil)
        if referencesOnly {
            return Array(directChatTaskIDs(for: request))
        }
        let selected = Set(state.settings.selectedSessions)
        return state.tasks.filter { task in
            !task.isArchived && task.responsibleSession.map { selected.contains($0) } == true
        }.map(\.id)
    }

    private func chatRevisions(
        for snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) -> [OrchestrationTaskID: Int] {
        Dictionary(uniqueKeysWithValues: state.tasks.filter { snapshots[$0.id] != nil }
            .map { ($0.id, $0.snapshot.revision) })
    }

    private func chatPrompt(
        for request: QueuedOrchestratorChatRequest,
        snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
    ) throws -> String {
        var chatState = state
        if request.isTaskFirstStart {
            chatState.tasks = []
        }
        if let chat = state.chat,
           let requestIndex = chat.lastIndex(where: { $0.id == request.message.id }) {
            chatState.chat = request.isTaskFirstStart ? [request.message] : Array(chat.prefix(through: requestIndex))
        }
        let inventory = refreshCockpitInventory == nil
            ? cockpitInventory + "\nFrischer Inventaranschluss fehlt; "
            + "Cache ist kein aktueller Zuordnungs-/Abwesenheitsbeweis."
            : cockpitInventory
        let actions = switch request.actions {
        case .all: OrchestratorActions.blockInstructions(inventory: inventory)
        case .startSession: OrchestratorActions.sessionStartInstructions(inventory: inventory)
        case .agentResolution:
            OrchestratorActions.agentResolutionInstructions(inventory: inventory, targets: request.agentTargets)
        case .readOnly:
            "Nur lesend antworten. Keine Aktionen oder Eingriffe vorschlagen oder als ausgeführt behaupten. "
                + "Gib keine Orchestrator-Aktionsblöcke aus.\nCockpitbestand (nur Evidenz):\n" + inventory
        }
        return try OrchestrationPrompt.make(
            state: chatState, snapshots: snapshots, directChat: true,
            directChatTaskIDs: directChatTaskIDs(for: request), sessionContexts: contexts,
        )
            + "\n" + actions
    }

    /// A direct chat keeps full evidence and session binding only for an exact task reference.
    /// General chat turns still list every selected task, but cannot silently turn a title or a
    /// project-name coincidence into authority over a task.
    private func directChatTaskIDs(for request: QueuedOrchestratorChatRequest) -> Set<OrchestrationTaskID> {
        Self.directChatTaskIDs(in: state, message: request.message)
    }

    static func directChatTaskIDs(
        in state: OrchestrationState, message: OrchestrationChatMessage,
    ) -> Set<OrchestrationTaskID> {
        let decisionTaskIDs = message.inReplyTo.map { replyID in
            state.journal.filter { $0.actionID == replyID }.map(\.taskID)
        } ?? []
        let explicitlyNamed = state.tasks.filter { task in
            message.text.localizedCaseInsensitiveContains(task.id.rawValue.uuidString)
        }.map(\.id)
        return Set(decisionTaskIDs + explicitlyNamed)
    }

    private func evaluateChat(
        _ prompt: String,
        accountID: AccountID,
        selected: [OrchestrationTaskID],
        generation bound: ChatRunGeneration, request: QueuedOrchestratorChatRequest,
    ) async throws -> OrchestrationAssessment {
        let watchdog = request.evaluationWaitLimit.map { watchNativeChat(request, limit: $0) }
        defer { watchdog?.cancel() }
        let access = beginSchedulingChatAccess(request, bound: bound)
        defer { endSchedulingChatAccess(access) }
        let scopedPrompt = prompt + (access.map { "\n" + Self.schedulingChatInstructions($0) } ?? "")
        return try await retryingBusyCoordinator(forUser: request.message.provenance == nil) {
            guard chatTurnMaySettle(request) else { throw CancellationError() }
            return try await runCoordinator(
                .chat, accountID: accountID, prompt: scopedPrompt, escalated: needsEscalation(selected),
                reads: Self.coordinatorReads(for: request), chatID: request.message.id,
                authorizeAccounting: { [weak self] in
                    guard let self else { throw CancellationError() }
                    try await authorizeChatCall(request, accountID: accountID, bound: bound, stage: .settlement)
                },
                authorizeDispatch: { [weak self] in
                    guard let self else { throw CancellationError() }
                    try await authorizeChatCall(request, accountID: accountID, bound: bound, stage: .dispatch)
                },
                authorize: { [weak self] in
                    guard let self else { throw CancellationError() }
                    try await authorizeChatCall(request, accountID: accountID, bound: bound, stage: .preparation)
                },
            )
        }
    }

    /// Only the flagged entry points of the user's own chat; an agent, session or bound native
    /// target never reads project files, whatever it claims (review aec9bce3, P1-1).
    static func coordinatorReads(for request: QueuedOrchestratorChatRequest) -> OrchestrationCoordinatorReads {
        request.userQuestion && request.message.provenance == nil && request.message.sessionOrigin == nil
            && request.nativeTarget == nil ? .userQuestion : .none
    }

    private func applyChatResult(
        _ result: OrchestrationAssessment, accountID: AccountID,
        request: QueuedOrchestratorChatRequest,
        snapshots: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
        revisions: [OrchestrationTaskID: Int],
    ) async throws -> OrchestrationChatMessage {
        guard chatTurnMaySettle(request) else { throw CancellationError() }
        evaluationCount += 1
        lastCheckedAt = Date()
        // Findings create later autonomous deliveries without a per-call permit; companion
        // requests use their explicit executor instead of entering that unbound proposal path.
        if request.actions == .all, request.authorize == nil {
            try apply(currentFindings(result.findings, revisions: revisions), snapshots: snapshots)
        }
        var (reply, actions) = OrchestratorActions.extract(from: result.reply ?? "")
        let readActions = actions.count
        if request.actions == .startSession {
            (reply, actions) = Self.spokenActions(reply, actions)
        } else if request.actions == .agentResolution {
            (reply, actions) = Self.agentResolutionActions(reply, actions)
        }
        var receipt: OrchestratorActionReceipt?
        // Only a block that decoded to nothing is unreadable; one filtered down to nothing was read.
        if request.allowsActions, readActions == 0, (result.reply ?? "").contains(OrchestratorActions.blockStart) {
            receipt = .init(text: "Die angeforderte Aktion war nicht lesbar; nichts ausgeführt.", failed: true)
        }
        if request.allowsActions, !actions.isEmpty {
            guard chatTurnMaySettle(request) else { throw CancellationError() }
            receipt = try await executeChatActions(actions, request: request)
        }
        // A foreground mail read returns data from Mail, not a coordinator statement. Keep the
        // receipt visible, but outside the durable user-agreement history used by later prompts.
        let mailReceipt = receipt != nil && actions.count == 1 && actions.first?.kind == .readMail
        let text = !request.allowsActions && !actions.isEmpty
            ? "Diese Anfrage hat keine Aktion ausgelöst. Bitte einen konkreten Auftrag an die gewünschte "
            + "Session senden."
            : Self.chatReplyText(reply, receipt: receipt)
        let response = OrchestrationChatMessage(
            role: .coordinator, text: text, inReplyTo: request.message.inReplyTo ?? request.message.id,
            outcome: receipt?.failed == true ? .failed : .answered,
            provenance: mailReceipt ? .externalAgentInformation : request.message.provenance,
            nativeReplyBinding: chatReplyBinding(request.nativeTarget, accountID: accountID, result: result),
        )
        appendChat(response, inferReplyTo: false)
        if receipt?.failed == true {
            chatQueue.recordActionFailure(response.id)
        }
        return response
    }

    /// A local coordinator answers on its provider binding, not on its per-run usage thread.
    private func chatReplyBinding(
        _ target: OrchestratorChatTarget?, accountID: AccountID, result: OrchestrationAssessment,
    ) -> OrchestrationChatMessage.NativeReplyBinding? {
        target.map {
            .init(
                accountID: accountID, requestThreadID: $0.threadID,
                threadID: usesClaudeCoordinator ? $0.threadID ?? result.threadID : result.threadID,
            )
        }
    }

    private func executeChatActions(
        _ actions: [OrchestratorAction], request: QueuedOrchestratorChatRequest,
    ) async throws -> OrchestratorActionReceipt {
        if actions.contains(where: { $0.kind == .readMail }) {
            guard request.actions == .all, request.authorize == nil, request.message.sessionOrigin == nil,
                  OrchestratorMailRequest.isExplicitMailQuestion(request.message.text),
                  actions.count == 1, let mail = actions.first?.mail, let mailReadHandler
            else { return .init(text: "Mails lesen braucht eine einzelne ausdrückliche Mailfrage.", failed: true) }
            do {
                return try await .init(text: mailReadHandler(mail), failed: false)
            } catch {
                return .init(text: error.localizedDescription, failed: true)
            }
        }
        if request.authorize != nil {
            let expectedGeneration = generation
            try await requireRequestAuthorization(request.authorize)
            guard workAllowed(), !Task.isCancelled, generation == expectedGeneration else { throw CancellationError() }
        }
        if let executeActions = request.executeActions {
            return await executeActions(actions)
        }
        guard request.authorize == nil else { throw OrchestrationError.permissionChanged }
        if let requestActionHandler {
            return await requestActionHandler(actions, request.message.text, request.message.id)
        }
        return await actionHandler?(actions, nil, request.message.text)
            ?? .init(text: "Aktionssteuerung ist nicht verbunden; nichts ausgeführt.", failed: true)
    }

    /// The orchestrator's own words stay visible and what its actions did follows below them
    /// (before, "Nachricht für X vorgemerkt." replaced the whole reply). A failed action still
    /// replaces the reply, whose optimistic "schon erledigt" would be wrong.
    public static func chatReplyText(_ reply: String, receipt: OrchestratorActionReceipt?) -> String {
        let reply = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if let receipt {
            return receipt.failed || reply.isEmpty ? receipt.text : "\(reply)\n\n\(receipt.text)"
        }
        return reply.isEmpty ? String(localized: "Bewertet, aber ohne direkte Antwort.", bundle: .main) : reply
    }
}

public extension OrchestrationController {
    /// Whether this failed reply only failed an action (the message arrived and was answered);
    /// asked once, then forgotten.
    func takeActionFailure(_ replyID: UUID) -> Bool {
        chatQueue.takeActionFailure(replyID)
    }
}

extension OrchestrationController {
    /// A spoken turn keeps project-lead requests and explicit new sessions only.
    static func spokenActions(
        _ reply: String, _ actions: [OrchestratorAction],
    ) -> (String, [OrchestratorAction]) {
        let allowed = actions.filter(OrchestratorActions.isSpokenSessionStart)
        guard allowed.count < actions.count else { return (reply, actions) }
        let note = String(
            localized: """
            Aus dem Gespräch leite ich Projektaufträge weiter oder starte ausdrücklich gewünschte Sessions; \
            andere Aktionen bitte im Chat schreiben.
            """,
            bundle: .main,
        )
        return (reply + "\n\n" + note, allowed)
    }
}
