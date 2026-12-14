import CoreDomain
import Foundation
import VoiceConversationAPI

public extension OrchestrationController {
    /// The user's own answer or instruction for one project, e.g. a reply to a question in the
    /// activity feed. It replaces open proposals for that task and goes through the guarded delivery.
    func instruct(
        taskID: OrchestrationTaskID, text: String, replyTo: UUID? = nil, actionID: UUID = UUID(),
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !state.journal.contains(where: { $0.actionID == actionID }) else { return }
        guard !trimmed.isEmpty, state.settings.mode != .observe,
              let task = state.tasks.first(where: { $0.id == taskID && !$0.isArchived }),
              let target = task.responsibleSession
        else {
            notice = String(localized: "Antworten ist im Modus Beobachten nicht möglich.", bundle: .main)
            return
        }
        if snapshots[taskID] == nil {
            _ = await refresh([taskID], generation: generation)
        }
        do { try await requireRequestAuthorization(authorize) } catch {
            notice = error.localizedDescription
            return
        }
        guard !state.journal.contains(where: { $0.actionID == actionID }) else { return }
        for index in state.journal.indices
            where state.journal[index].taskID == taskID && state.journal[index].deliveryState == .proposed {
            state.journal[index].deliveryState = .superseded
        }
        var decision = OrchestrationDecision(
            actionID: actionID,
            taskID: taskID, target: target, sourceRevision: task.snapshot.revision,
            taskInstructionRevision: task.instructionRevision,
            policyRevision: state.settings.policy.version, mode: state.settings.mode,
            proposal: String(trimmed.prefix(6000)),
            reason: String(localized: "Direkte Antwort aus dem Cockpit.", bundle: .main),
            configuredProvider: task.snapshot.configuredProvider,
            deliveryState: .proposed, createdAt: Date(), updatedAt: Date(),
        )
        decision.actionKind = .userReply
        decision.inReplyTo = replyTo
        state.journal.append(decision)
        await deliver(decision.actionID, generation: generation, userInitiated: true, authorize: authorize)
        await cancelUnboundDirectRequest(decision.actionID, authorize: authorize)
        await markWorkingAfterAcceptedReply(taskID: taskID, actionID: decision.actionID)
    }

    private func cancelUnboundDirectRequest(_ actionID: UUID, authorize: (@Sendable () async throws -> Void)?) async {
        guard authorize != nil,
              let decision = state.journal.first(where: { $0.actionID == actionID }),
              decision.deliveryState == .proposed else { return }
        let reason = if contexts[decision.target] == nil {
            "DELIVERY_CONTEXT_UNAVAILABLE: Die ursprüngliche Session ist nicht mit der Laufzeit verbunden."
        } else if snapshots[decision.taskID] == nil {
            "DELIVERY_SNAPSHOT_UNAVAILABLE: Für den gespeicherten Auftrag fehlt "
                + "eine aktuelle Laufzeitaufnahme."
        } else if delivering.contains(decision.target) {
            "DELIVERY_ALREADY_ACTIVE: Eine vorherige Zustellung an diese Session ist noch aktiv."
        } else {
            "DELIVERY_NOT_ADMITTED: Der gespeicherte Auftrag wurde nicht zur Zustellung angenommen."
        }
        changeDecision(actionID) {
            $0.deliveryState = .cancelled
            $0.outcome = reason
        }
        do { try await persist() } catch { fail(error) }
    }

    private func markWorkingAfterAcceptedReply(taskID: OrchestrationTaskID, actionID: UUID) async {
        // The user decided; until the next assessment the task is back at work, not waiting.
        if let index = state.tasks.firstIndex(where: { $0.id == taskID }),
           state.journal.last(where: { $0.actionID == actionID })?.deliveryState == .accepted {
            if state.tasks[index].snapshot.status == .decisionRequired {
                state.tasks[index].snapshot.status = .working
            }
            if state.tasks[index].snapshot.blocker?.kind == .userDecision {
                state.tasks[index].snapshot.blocker = nil
            }
            try? await persist()
        }
    }

    /// Exact session UUID is resolved by AppShell before this call. The persisted decision and
    /// native clientUserMessageID are the request ID, so a redelivery cannot start a second turn.
    func submitVoiceInstruction(
        _ request: VoiceBackendRequest,
        taskID: OrchestrationTaskID,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async -> VoiceBackendReply {
        do { try await requireRequestAuthorization(authorize) } catch {
            return .init(request: request, status: .rejected, text: error.localizedDescription)
        }
        guard let target = request.targetSessionID,
              let task = state.tasks.first(where: {
                  $0.id == taskID && !$0.isArchived && $0.responsibleSession?.sessionID.rawValue == target
              }) else {
            return .init(request: request, status: .rejected, text: "Die ausgewählte Session ist nicht mehr verfügbar.")
        }
        let trimmed = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .init(request: request, status: .rejected, text: "Der Auftrag ist leer.")
        }
        if let existing = state.journal.first(where: { $0.actionID == request.id }) {
            guard existing.taskID == taskID, existing.proposal == trimmed else {
                return .init(request: request, status: .rejected, text: "Anfrage-ID gehört zu einem anderen Auftrag.")
            }
            return Self.voiceDeliveryReply(request, decision: existing)
        }
        let origin = task.responsibleSession.flatMap { contexts[$0]?.title } ?? target.uuidString
        appendChat(.init(id: request.id, role: .user, text: trimmed, sessionOrigin: origin))
        do {
            try await persist()
        } catch {
            return .init(request: request, status: .failed, text: "Der Auftrag konnte nicht sicher gespeichert werden.")
        }
        await instruct(
            taskID: taskID, text: trimmed, replyTo: request.id, actionID: request.id, authorize: authorize,
        )
        guard let decision = state.journal.first(where: { $0.actionID == request.id }) else {
            return .init(request: request, status: .rejected, text: notice ?? "Der Auftrag wurde nicht zugestellt.")
        }
        let reply = Self.voiceDeliveryReply(request, decision: decision)
        appendChat(.init(role: .coordinator, text: reply.text, inReplyTo: request.id, sessionOrigin: origin))
        try? await persist()
        return reply
    }

    private static func voiceDeliveryReply(
        _ request: VoiceBackendRequest, decision: OrchestrationDecision,
    ) -> VoiceBackendReply {
        switch decision.deliveryState {
        case .accepted, .effective:
            .init(
                request: request,
                status: .submitted,
                text: "Der Auftrag ist in der ausgewählten Session angekommen. Die Arbeit läuft weiter.",
            )
        case .sending, .unknown:
            .init(
                request: request,
                status: .failed,
                text: "Die Zustellung ist unklar. Bitte den Sessionstand prüfen, bevor du erneut sendest.",
            )
        default:
            .init(
                request: request,
                status: .rejected,
                text: decision.outcome ?? "Die Session hat den Auftrag nicht angenommen.",
            )
        }
    }
}

extension OrchestrationController {
    /// A rejected per-call permit is a known pre-effect denial, not an uncertain transport result.
    func requireRequestAuthorization(_ authorize: (@Sendable () async throws -> Void)?) async throws {
        do { try await authorize?() }
        catch is CancellationError { throw CancellationError() }
        catch {
            throw OrchestrationCompletionError(reason: "REQUEST_AUTHORIZATION_DENIED: " + error.localizedDescription)
        }
    }

    func requirePermission(
        _ decision: OrchestrationDecision, task: OrchestrationTask, generation expected: Int,
        userInitiated: Bool = false,
    ) throws {
        guard let current = state.tasks.first(where: { $0.id == task.id && !$0.isArchived }) else {
            throw OrchestrationCompletionError(reason: "DELIVERY_TASK_UNAVAILABLE: Der ursprüngliche Auftrag fehlt.")
        }
        try requireDeliveryBinding(decision, task: current)
        try requireCompletionAcceptance(decision)
        if userInitiated, decision.taskInstructionRevision != current.instructionRevision {
            throw OrchestrationCompletionError(
                reason: "DELIVERY_INSTRUCTION_CHANGED: Der Nutzerauftrag wurde inzwischen geändert.",
            )
        }
        if !userInitiated {
            guard generation == expected else {
                throw OrchestrationCompletionError(
                    reason: "DELIVERY_GENERATION_CHANGED: Der Arbeitsstand wurde erneuert.",
                )
            }
            guard decision.policyRevision == state.settings.policy.version else {
                throw OrchestrationCompletionError(reason: "DELIVERY_POLICY_CHANGED: Die Steuerregeln wurden geändert.")
            }
            guard decision.sourceRevision == current.snapshot.revision,
                  current.snapshot.isFresh, !current.source.goal.isEmpty else {
                throw OrchestrationCompletionError(
                    reason: "DELIVERY_EVIDENCE_STALE: Der Auftragsstand ist nicht aktuell bestätigt.",
                )
            }
        }
        try requireQuotaAvailable(decision.target.accountID)
    }

    private func requireDeliveryBinding(_ decision: OrchestrationDecision, task: OrchestrationTask) throws {
        guard task.responsibleSession == decision.target else {
            throw OrchestrationCompletionError(
                reason: "DELIVERY_TARGET_CHANGED: Die Account-/Session-/Threadbindung wurde geändert.",
            )
        }
        guard state.settings.enabled else {
            throw OrchestrationCompletionError(reason: "DELIVERY_DISABLED: Die Orchestrierung ist deaktiviert.")
        }
        guard state.settings.mode != .observe else {
            throw OrchestrationCompletionError(reason: "DELIVERY_OBSERVE_ONLY: Die Orchestrierung beobachtet nur.")
        }
        guard !isPaused else {
            throw OrchestrationCompletionError(reason: "DELIVERY_PAUSED: Die Orchestrierung ist pausiert.")
        }
        guard state.settings.selectedSessions.contains(decision.target) else {
            throw OrchestrationCompletionError(
                reason: "DELIVERY_SELECTION_CHANGED: Die ursprüngliche Session ist nicht mehr ausgewählt.",
            )
        }
        guard decision.target.threadID != state.settings.orchestratorThreadID else {
            throw OrchestrationCompletionError(
                reason: "DELIVERY_COORDINATOR_TARGET: Der Orchestrator darf sich nicht selbst beauftragen.",
            )
        }
    }
}
