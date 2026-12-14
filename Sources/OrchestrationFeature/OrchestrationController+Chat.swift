import CoreDomain
import Foundation

/// What a chat turn may do in the Cockpit besides answering.
public enum OrchestratorChatActions: Sendable {
    /// Answers only; action blocks are ignored.
    case readOnly
    /// Spoken project-lead requests and explicitly requested new sessions only.
    case startSession
    /// A confirmed Cockpit session's information: forward it to a project lead, waking it, nothing else
    /// (`OrchestratorActions.agentResolutionKinds`). Asked to forward a lead's request, the
    /// orchestrator could only answer that it may not (24.10.2026).
    case agentResolution
    case all
}

struct OrchestratorChatTarget {
    let accountID: AccountID?
    let threadID: String?
    let generation: Int
    var controlGeneration = 0
}

struct QueuedOrchestratorChatRequest {
    let message: OrchestrationChatMessage
    let nativeTarget: OrchestratorChatTarget?
    let actions: OrchestratorChatActions
    let authorize: (@Sendable () async throws -> Void)?
    let executeActions: (@MainActor ([OrchestratorAction]) async -> OrchestratorActionReceipt)?
    /// Only durable external inbox delivery is bounded while another evaluation owns the coordinator.
    /// It must settle without cancelling that foreign evaluation or risking a later duplicate send.
    let evaluationWaitLimit: Duration?
    let continuation: CheckedContinuation<OrchestrationChatMessage?, Never>
    var schedulingAccess: OrchestrationSchedulingChatAccess?
    /// False while preparing the call or waiting after a known refusal.
    var awaitingNativeReply = false
    /// Set only by the user's own chat entry points; see `OrchestrationCoordinatorReads`.
    var userQuestion = false
    /// With `.agentResolution`: the leads the asking session may reach, as the Cockpit checks them.
    var agentTargets: String?

    var allowsActions: Bool {
        actions != .readOnly
    }
}

public extension OrchestrationController {
    var chatMessages: [OrchestrationChatMessage] {
        state.chat ?? []
    }

    /// Keep activity indicators scoped to the displayed conversation without creating another queue.
    func hasPendingChat(provenance: OrchestrationChatMessage.Provenance?) -> Bool {
        chatQueue.hasPending(provenance: provenance)
    }

    func isRespondingToChat(provenance: OrchestrationChatMessage.Provenance?) -> Bool {
        chatQueue.isResponding(provenance: provenance)
    }

    /// A request executor replaces the global handler only for this turn, after its action filter.
    /// It also routes migration requests through normal assessment instead of the global shortcut.
    @discardableResult
    func sendChat(
        _ text: String,
        inReplyTo: UUID? = nil,
        requestID: UUID = UUID(),
        allowsActions: Bool = true,
        actions: OrchestratorChatActions? = nil,
        provenance: OrchestrationChatMessage.Provenance? = nil,
        replyingTo: UUID? = nil,
        bindNativeTarget: Bool = false,
        userQuestion: Bool = false,
        authorize: (@Sendable () async throws -> Void)? = nil,
        executeActions: (@MainActor ([OrchestratorAction]) async -> OrchestratorActionReceipt)? = nil,
        agentTargets: String? = nil,
        evaluationWaitLimit: Duration? = nil,
    ) async -> OrchestrationChatMessage? {
        guard workAllowed(), !Task.isCancelled else { return nil }
        let quote = replyingTo.flatMap { id in chatMessages.first { $0.id == id } }.map(OrchestrationChatQuote.init)
        guard replyingTo == nil || quote != nil else {
            notice = String(localized: "Die ausgewählte Nachricht ist nicht mehr im Verlauf.", bundle: .main)
            return nil
        }
        let expectedCancellationGeneration = chatQueue.cancellationGeneration
        let nativeTarget = nativeChatTarget(provenance, required: bindNativeTarget)
        guard await chatRequestAuthorized(authorize), workAllowed(), !Task.isCancelled,
              chatQueue.cancellationGeneration == expectedCancellationGeneration
        else { return nil }
        let actions: OrchestratorChatActions = provenance == .externalAgentInformation
            ? (actions == .agentResolution ? .agentResolution : .readOnly)
            : actions ?? (allowsActions ? .all : .readOnly)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard chatRequestFitsStoredScope(
            trimmed, actions: actions, provenance: provenance,
            authorize: authorize, executeActions: executeActions,
        ) else { return nil }
        let admission = await admitChatMessage(
            trimmed, requestID: requestID, inReplyTo: inReplyTo, provenance: provenance,
            quote: quote, target: nativeTarget, bindNativeTarget: bindNativeTarget,
        )
        guard let message = admission.request else { return admission.reply }
        guard await chatRequestAuthorized(authorize), workAllowed(), !Task.isCancelled,
              chatQueue.cancellationGeneration == expectedCancellationGeneration
        else { return nil }
        return await replyOrEnqueueChatRequest(
            message, text: trimmed, nativeTarget: nativeTarget, actions: actions,
            userQuestion: userQuestion, authorize: authorize, executeActions: executeActions,
            agentTargets: agentTargets, evaluationWaitLimit: evaluationWaitLimit,
        )
    }

    /// An explicit command in the user's own chat can start a project campaign even while the
    /// coordinator's native evaluation is unavailable. Agent information and spoken requests
    /// never enter this path; the AppShell handler still checks the persisted user request.
    func directProjectCampaignReply(
        _ message: OrchestrationChatMessage, text: String, actions: OrchestratorChatActions,
        authorize: (@Sendable () async throws -> Void)?,
        executeActions: (@MainActor ([OrchestratorAction]) async -> OrchestratorActionReceipt)?,
    ) async throws -> OrchestrationChatMessage? {
        guard actions == .all, authorize == nil, executeActions == nil,
              message.provenance == nil, message.sessionOrigin == nil,
              message.text == text,
              text.hasPrefix(OrchestratorActions.blockStart),
              let handler = requestActionHandler else { return nil }
        let parsed = OrchestratorActions.extract(from: text).actions
        guard parsed.count == 1, parsed[0].kind == .projectTask,
              parsed[0].projects?.isEmpty == false else { return nil }
        try Task.checkCancellation()
        let receipt = await handler(parsed, text, message.id)
        // Once a durable action is admitted, keep its answer even if the chat closes meanwhile.
        let reply = OrchestrationChatMessage(
            role: .coordinator, text: receipt.text, inReplyTo: message.inReplyTo ?? message.id,
            outcome: receipt.failed ? .failed : .answered,
        )
        appendChat(reply, inferReplyTo: false)
        try? await persist()
        return reply
    }

    func migrationChatReply(
        _ message: OrchestrationChatMessage, text: String, actions: OrchestratorChatActions,
    ) async -> OrchestrationChatMessage? {
        guard actions == .all, ClaudeMigrationIntent.isExplicitBatchRequest(text),
              let claudeMigrationHandler else { return nil }
        claudeMigrationHandler(text)
        let reply = OrchestrationChatMessage(
            role: .coordinator,
            text: "Die Kontextübernahme wird vorbereitet. Im YOLO-Modus verwende ich den gewählten "
                + "Codex-Account und das Modell; sonst öffnet sich die Auswahl.",
            inReplyTo: message.inReplyTo,
        )
        appendChat(reply, inferReplyTo: false)
        try? await persist()
        return reply
    }

    private func nativeChatTarget(
        _ provenance: OrchestrationChatMessage.Provenance?, required: Bool,
    ) -> OrchestratorChatTarget? {
        guard required || provenance == .externalAgentInformation else { return nil }
        return .init(
            accountID: state.settings.orchestratorAccountID,
            threadID: coordinatorMessageThread, generation: generation,
            controlGeneration: controlGeneration,
        )
    }

    private func chatRequestAuthorized(_ authorize: (@Sendable () async throws -> Void)?) async -> Bool {
        guard authorize != nil else { return true }
        do { try await requireRequestAuthorization(authorize); return true } catch {
            notice = error.localizedDescription
            return false
        }
    }

    func clearChat() async {
        state.chat = chatMessages.filter { $0.workerReportAwaitingAcknowledgement == true || $0.retainsSessionStart }
        await cancelQueuedChat(interruptingTurn: isAnsweringChat)
        try? await persist()
    }

    func cancelChat() async {
        guard chatQueue.hasActiveWork else { return }
        await cancelQueuedChat(interruptingTurn: isAnsweringChat)
        appendChat(
            .init(role: .coordinator, text: String(localized: "Chat-Anfrage abgebrochen.", bundle: .main)),
            inferReplyTo: false,
        )
        try? await persist()
    }

    private func cancelQueuedChat(interruptingTurn: Bool) async {
        chatQueue.cancelAll(clearProcessor: false)
        if interruptingTurn {
            await runtime.cancelEvaluation()
        }
    }
}

extension OrchestrationController {
    func appendChat(_ message: OrchestrationChatMessage, inferReplyTo: Bool = true) {
        var chat = state.chat ?? []
        var message = message
        if inferReplyTo, message.role == .coordinator, !message.isCockpitEvent, message.inReplyTo == nil,
           message.sessionOrigin == nil, message.provenance == nil,
           let last = chat.last(where: { !$0.isCockpitEvent && $0.provenance == nil }), last.role == .user {
            message = .init(
                id: message.id,
                role: .coordinator,
                text: message.text,
                createdAt: message.createdAt,
                inReplyTo: last.inReplyTo,
                outcome: message.outcome,
            )
        }
        chat.append(message)
        state.chat = retainedChatHistory(chat)
    }

    /// How long a chat message stays; user decision 25.10.2026 (review P2-4), as quoted file contents
    /// otherwise stayed until evicted or cleared by hand.
    static let chatRetention: TimeInterval = 30 * 24 * 60 * 60

    /// Internal traffic and visible Cockpit notices must not evict the user's conversation: each
    /// keeps its own bound, and nothing older than `chatRetention` stays. Pending receipts and session
    /// starts retain their own boundary.
    func retainedChatHistory(
        _ messages: [OrchestrationChatMessage], now: Date = Date(),
    ) -> [OrchestrationChatMessage] {
        let requests = OrchestrationChatMessage.userSessionRequestIDs(in: messages)
        let oldest = now.addingTimeInterval(-Self.chatRetention)
        var channelCounts: [RetentionChannel: Int] = [:]
        return Array(messages.reversed().filter {
            if $0.workerReportAwaitingAcknowledgement == true || $0.retainsSessionStart {
                return true
            }
            guard $0.createdAt >= oldest else { return false }
            let channel: RetentionChannel = $0.isInternalCommunication(userSessionRequests: requests) ? .internal
                // Answers always name their request; a coordinator line without one is a Cockpit notice.
                : $0.role == .coordinator && $0.inReplyTo == nil ? .notice : .conversation
            channelCounts[channel, default: 0] += 1
            return channelCounts[channel, default: 0] <= OrchestrationChatMessage.maximumStoredMessages
        }.reversed())
    }

    /// A restored chat follows the same retention before anything is shown; true when it removed messages.
    func removeExpiredChat() -> Bool {
        guard let chat = state.chat else { return false }
        let retained = retainedChatHistory(chat)
        guard retained.count != chat.count else { return false }
        state.chat = retained
        return true
    }

    private enum RetentionChannel {
        case `internal`, notice, conversation
    }

    func answerChat() async {
        scheduleChatProcessing()
    }

    func scheduleChatProcessing() {
        chatQueue.startProcessing(
            workAllowed: workAllowed(),
            isTransferringCoordinator: isTransferringCoordinator,
        ) { [weak self] processorID in
            await self?.processQueuedChat(id: processorID)
        }
    }
}

public extension OrchestrationController {
    var pendingCount: Int {
        pending.count
    }

    func reportConnectionError(_ error: Error) {
        notice = error.localizedDescription
    }
}
