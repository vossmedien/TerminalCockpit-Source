import CoreDomain
import Foundation

extension QueuedOrchestratorChatRequest {
    var isTaskFirstStart: Bool {
        actions == .startSession && message.text.hasPrefix(NewSessionTaskRequest.promptPrefix)
    }
}

public extension OrchestratorAction {
    /// The journal's intent prefix; the Cockpit adds it to a `handoff_id` exactly once.
    static let handoffPrefix = "worker-handoff:"

    /// A `handoff_id` without any leading intent prefix: a lead that passed the journal's intent ID
    /// (once or twice prefixed) gets the bare ID back instead of a start that fails later. Nil when
    /// nothing remains, so the start asks for a stable ID.
    static func normalizedHandoffID(_ value: String?) -> String? {
        guard var id = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        while id.hasPrefix(handoffPrefix) {
            id = String(id.dropFirst(handoffPrefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return id.isEmpty ? nil : id
    }

    /// Decode selection aliases once at the shared intake boundary; encode canonical keys only.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            kind: values.decode(Kind.self, forKey: .kind),
            project: values.decodeIfPresent(String.self, forKey: .project),
            projects: values.decodeIfPresent([String].self, forKey: .projects),
            provider: values.decodeIfPresent(String.self, forKey: .provider),
            task: values.decodeIfPresent(String.self, forKey: .task),
            goal: values.decodeIfPresent(String.self, forKey: .goal),
            worktree: values.decodeIfPresent(Bool.self, forKey: .worktree),
            link: values.decodeIfPresent(String.self, forKey: .link),
            role: values.decodeIfPresent(String.self, forKey: .role),
            session: values.decodeIfPresent(String.self, forKey: .session),
            text: values.decodeIfPresent(String.self, forKey: .text),
            contract: values.decodeIfPresent(DelegationContract.self, forKey: .contract),
            account: values.decodeIfPresent(String.self, forKey: .account),
            model: Self.selection(from: decoder, keys: [.modell, .model]),
            reasoning: Self.selection(from: decoder, keys: [.reasoning, .reasoningEffort, .snakeReasoning]),
            accounts: values.decodeIfPresent([String].self, forKey: .accounts),
            reservePercent: values.decodeIfPresent(Int.self, forKey: .reservePercent),
            enabled: values.decodeIfPresent(Bool.self, forKey: .enabled),
            title: values.decodeIfPresent(String.self, forKey: .title),
            path: values.decodeIfPresent(String.self, forKey: .path),
            registerExisting: values.decodeIfPresent(Bool.self, forKey: .registerExisting),
            jev: values.decodeIfPresent(DecisionSettingsChange.self, forKey: .jev),
            sandboxMode: values.decodeIfPresent(String.self, forKey: .sandboxMode),
            approvalPolicy: values.decodeIfPresent(String.self, forKey: .approvalPolicy),
            handoffID: Self.normalizedHandoffID(values.decodeIfPresent(String.self, forKey: .handoffID)),
            workDraft: values.decodeIfPresent(NativeInstructionWorkDraft.self, forKey: .workDraft),
            decisionID: values.decodeIfPresent(UUID.self, forKey: .decisionID),
            planFirst: values.decodeIfPresent(Bool.self, forKey: .planFirst),
            agentMode: values.decodeIfPresent(String.self, forKey: .agentMode),
            skipInterview: values.decodeIfPresent(Bool.self, forKey: .skipInterview),
        )
        mail = try values.decodeIfPresent(OrchestratorMailRequest.self, forKey: .mail)
    }

    private enum SelectionKey: String, CodingKey {
        case modell, model, reasoning, reasoningEffort
        case snakeReasoning = "reasoning_effort"
    }

    private static func selection(from decoder: any Decoder, keys: [SelectionKey]) throws -> String? {
        let values = try decoder.container(keyedBy: SelectionKey.self)
        let supplied = try keys.filter { values.contains($0) }.map {
            try values.decodeIfPresent(String.self, forKey: $0)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let first = supplied.first else { return nil }
        guard first?.isEmpty != true, supplied.allSatisfy({ $0 == first }) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "Conflicting or empty model/reasoning selection",
            ))
        }
        return first
    }
}

public extension OrchestrationController {
    var sessionStartRequests: [OrchestrationChatMessage] {
        chatMessages.filter { $0.sessionStart != nil }
    }

    func sessionStartRequest(_ id: UUID) -> OrchestrationChatMessage? {
        chatMessages.first { $0.id == id && $0.sessionStart != nil }
    }

    /// The first save retains the original; only a second durable queued state permits assessment.
    func admitSessionStart(
        _ text: String, id: UUID, intent: OrchestrationChatMessage.SessionStart,
    ) async throws {
        guard didLoad, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OrchestrationError.stale
        }
        if let existing = chatMessages.first(where: { $0.id == id }) {
            guard existing.role == .user, existing.text == text,
                  existing.sessionStart?.matchesIntent(intent) == true else { throw OrchestrationError.stale }
            // A failed acknowledgement never grants a fresh launch or a changed task.
            try await persist()
            return
        }
        appendChat(.init(
            id: id, role: .user, text: text, isEvent: true,
            preservesValidatedRequest: true, sessionStart: intent,
        ))
        try await persist()
        try await updateSessionStart(id, phase: .queued, detail: "Aufgabe dauerhaft aufgenommen.")
    }

    /// Read the durable state before claiming: an in-memory intake with a failed save is not admission.
    func beginSessionStart(_ id: UUID, attemptID: UUID) async throws -> Bool {
        guard let current = sessionStartRequest(id), current.sessionStart?.phase == .queued else { return false }
        let saved = try await persistence.loadOrchestration().chat?.first { $0.id == id }
        guard saved?.role == current.role, saved?.text == current.text,
              saved?.sessionStart == current.sessionStart,
              sessionStartRequest(id)?.sessionStart == current.sessionStart else { return false }
        try await updateSessionStart(
            id, phase: .assessing, attemptID: attemptID,
            detail: current.sessionStart?.manual == nil ? "Anbieter, Modell und Denkstufe werden gewählt."
                : String(localized: "Session startet mit den gewählten Einstellungen.", bundle: .main),
        )
        return true
    }

    func updateSessionStart(
        _ id: UUID, phase: OrchestrationChatMessage.SessionStart.Phase,
        attemptID: UUID? = nil, expectedAttempt: UUID? = nil, detail: String,
    ) async throws {
        guard let index = state.chat?.firstIndex(where: { $0.id == id }),
              let current = state.chat?[index].sessionStart,
              expectedAttempt == nil || current.attemptID == expectedAttempt else { throw OrchestrationError.stale }
        state.chat?[index].sessionStart?.phase = phase
        state.chat?[index].sessionStart?.detail = detail
        if let attemptID {
            state.chat?[index].sessionStart?.attemptID = attemptID
        }
        try await persist()
    }

    func requireSessionStartAttempt(_ id: UUID, _ attemptID: UUID) throws {
        guard let intake = sessionStartRequest(id)?.sessionStart else { return }
        guard intake.phase == .assessing, intake.attemptID == attemptID else { throw OrchestrationError.stale }
    }

    func hasChatRequest(_ id: UUID) -> Bool {
        chatQueue.hasRequest(id)
    }
}

extension OrchestrationController {
    /// Persistence failure leaves an uncertain intake visible but never launches its native turn.
    func admitChatMessage(
        _ text: String, requestID: UUID, inReplyTo: UUID?,
        provenance: OrchestrationChatMessage.Provenance?, quote: OrchestrationChatQuote?,
        target: OrchestratorChatTarget?, bindNativeTarget: Bool,
    ) async -> (request: OrchestrationChatMessage?, reply: OrchestrationChatMessage?) {
        guard !text.isEmpty,
              !bindNativeTarget || text.utf8.count <= NativeInstructionRecord.maximumTextBytes else {
            notice = "Chat-Auftrag überschreitet den vollständig zustellbaren Umfang."
            return (nil, nil)
        }
        let message = OrchestrationChatMessage(
            id: requestID, role: .user, text: text,
            inReplyTo: bindNativeTarget ? requestID : inReplyTo, provenance: provenance,
            nativeReplyBinding: bindNativeTarget ? target.flatMap { target in
                guard let account = target.accountID, let thread = target.threadID, !thread.isEmpty else { return nil }
                return .init(accountID: account, requestThreadID: thread, threadID: thread)
            } : nil,
            quotedMessage: quote,
            preservesValidatedRequest: bindNativeTarget || text.hasPrefix(NewSessionTaskRequest.promptPrefix),
        )
        guard !bindNativeTarget || message.nativeReplyBinding != nil else { return (nil, nil) }
        if let existing = chatMessages.first(where: { $0.id == requestID }) {
            return (nil, repeatedChatReply(
                existing, text: message.text, inReplyTo: message.inReplyTo, provenance: provenance,
                quote: quote, target: target,
            ))
        }
        appendChat(message)
        do { try await persist() } catch {
            notice = error.localizedDescription
            return (nil, nil)
        }
        return (message, nil)
    }

    /// Existing persisted requests are reconciled, never submitted again after an uncertain turn.
    func repeatedChatReply(
        _ existing: OrchestrationChatMessage, text: String, inReplyTo: UUID?,
        provenance: OrchestrationChatMessage.Provenance?, quote: OrchestrationChatQuote?,
        target: OrchestratorChatTarget?,
    ) -> OrchestrationChatMessage? {
        guard existing.role == .user, existing.text == text, existing.inReplyTo == inReplyTo,
              existing.provenance == provenance, existing.quotedMessage == quote,
              existing.nativeReplyBinding.map({ binding in
                  binding.accountID == target?.accountID && (binding.requestThreadID == target?.threadID
                      || chatMessages.contains { $0.role == .coordinator && $0.inReplyTo == inReplyTo
                          && $0.nativeReplyBinding?.accountID == binding.accountID
                          && $0.nativeReplyBinding?.requestThreadID == binding.requestThreadID
                          && $0.nativeReplyBinding?.threadID == target?.threadID
                      })
              }) ?? (target == nil || provenance == .externalAgentInformation) else {
            notice = "Chat-Anfrage-ID gehört zu einem anderen Auftrag oder Ziel."
            return nil
        }
        return chatMessages.last { reply in
            guard reply.role == .coordinator, reply.inReplyTo == (inReplyTo ?? existing.id) else { return false }
            guard let binding = existing.nativeReplyBinding else { return true }
            return reply.nativeReplyBinding?.accountID == binding.accountID
                && reply.nativeReplyBinding?.requestThreadID == binding.requestThreadID
        }
    }
}
