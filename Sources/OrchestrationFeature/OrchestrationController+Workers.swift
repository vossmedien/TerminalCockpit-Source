import CoreDomain
import Foundation

public extension OrchestrationController {
    /// A session asked (through the Cockpit MCP tool) to hand work to another provider. The
    /// coordinator plans the worker; the user approves the plan before anything starts.
    func planDelegation(
        sessionID: SessionID, sessionTitle: String, task: String, provider: String?, reason: String?,
        contract: DelegationContract? = nil, busyWait: Duration = .seconds(600), turnLimit: Duration? = nil,
    ) async -> OrchestrationSessionRequestResult {
        let wish = provider.map { "Gewünschter Anbieter: \($0)" } ?? "Anbieter frei wählbar"
        appendChat(.init(
            role: .user, text: "@\(sessionTitle) möchte abgeben (\(wish)): \(task)",
            isEvent: true, sessionOrigin: sessionTitle,
        ))
        let request = """
        Die Session möchte diesen Teilauftrag an einen Worker abgeben. \(wish). \
        Begründung: \(reason ?? "keine"). Auftrag: \(task)
        Vertrag der Session: \(Self.contractText(contract))
        Plane genau eine Aktion session_starten mit "verknuepfen": "diese" und "worktree": true. \
        Formuliere den Auftrag für den Worker vollständig und eigenständig verständlich; übernimm den \
        Anbieterwunsch, wenn er passt. Übernimm den Vertrag in "vertrag" und schärfe ihn nur, wo er \
        unklar ist; ohne Abnahmekriterien, eigene Dateien und Stop-Bedingung startet kein Worker. \
        Begründe deine Wahl in antwort in einem Satz.
        """
        var result = await answerSessionRequest(
            sessionID: sessionID, sessionTitle: sessionTitle, request: request, fullMessage: task, recordsUser: false,
            busyWait: busyWait, turnLimit: turnLimit,
        )
        let strategy = state.tasks.last {
            !$0.isArchived && $0.responsibleSession?.sessionID == sessionID
        }?.modelStrategy
        result.actions = Self.workerActions(result.actions, preserving: strategy)
        return result
    }

    /// A manually fixed parent model also constrains its same-provider workers. Automatic
    /// routing remains available when the parent has not made that explicit choice.
    nonisolated static func workerActions(
        _ actions: [OrchestratorAction], preserving strategy: OrchestrationModelStrategy?,
    ) -> [OrchestratorAction] {
        guard strategy?.kind == .fixed, let selection = strategy?.selection else { return actions }
        return actions.map { action in
            var action = action
            let provider = action.provider?.lowercased() ?? "codex"
            let matches = selection.effectiveProvider == .claudeCode ? provider == "claude" : provider == "codex"
            if action.kind == .startSession, matches {
                action.model = selection.model
                action.reasoning = selection.reasoningEffort
            }
            return action
        }
    }

    static func contractText(_ contract: DelegationContract?) -> String {
        guard let contract else { return "keiner – lege Abnahmekriterien, Dateien, Nicht-Ziele und Stopp selbst fest" }
        return [
            "Abnahme: " + contract.acceptanceCriteria.joined(separator: "; "),
            "Dateien: " + contract.ownedFiles.joined(separator: ", "),
            "Nicht-Ziele: " + (contract.nonGoals.isEmpty ? "keine" : contract.nonGoals.joined(separator: "; ")),
            "Prüfbudget: " + (contract.checkBudget ?? "aus dem Risiko"),
            "Stopp: " + contract.stopCondition,
        ].joined(separator: " | ")
    }

    /// Something that happened outside an assessment, e.g. a worker's report, kept in the chat so
    /// the coordinator knows it at its next look.
    /// A note answers no request, so it never borrows the last user message as its reply target.
    func noteInChat(_ text: String, visible: Bool = false) async {
        appendChat(.init(role: .coordinator, text: text, isEvent: visible ? nil : true), inferReplyTo: false)
        try? await persist()
    }

    /// Called only after the report's existing claim/finish gate. New evidence can change an
    /// owner's next step without changing its native revision; paused coordination stays paused.
    func noteWorkerReport(_ text: String, sessionIDs: [SessionID?], visible: Bool = false) async {
        appendChat(.init(
            role: .coordinator, text: text, isEvent: visible ? nil : true,
            provenance: .externalAgentInformation,
        ), inferReplyTo: false)
        try? await persist()
        enqueueInformationAssessment(sessionIDs: sessionIDs)
    }

    /// The caller has claimed and recorded new information from these existing sources. Queue
    /// only their selected original tasks; this grants no actions and does not resume coordination.
    func enqueueInformationAssessment(
        sessionIDs: [SessionID?], matching sourceIdentity: OrchestrationSessionIdentity? = nil,
    ) {
        let sessions = Set(sessionIDs.compactMap(\.self))
        let selected = Set(state.settings.selectedSessions)
        var queued = Set(pending)
        for task in state.tasks where !task.isArchived {
            guard let identity = task.responsibleSession, sessions.contains(identity.sessionID),
                  selected.contains(identity),
                  sourceIdentity == nil || sourceIdentity == identity else { continue }
            dependencyRefreshes.insert(task.id)
            if queued.insert(task.id).inserted {
                pending.append(task.id)
            }
        }
        scheduleEvaluation()
    }

    /// Capture the current chat/configuration boundary before intake. A missing reply keeps the
    /// original thread; rotation is admissible only with this request's actual native reply binding.
    /// A local coordinator stays on its provider binding; its per-run usage thread is no rotation.
    func informationAssessmentThread(requestID: UUID) -> @MainActor (OrchestrationChatMessage?) -> String? {
        let settings = state.settings, expectedGeneration = generation, bound = coordinatorMessageThread
        let changedAt = coordinatorChangedAt, cancellation = chatQueue.cancellationGeneration,
            local = usesClaudeCoordinator
        return { [weak self] answer in
            guard let self, workAllowed(), !Task.isCancelled, generation == expectedGeneration,
                  coordinatorChangedAt == changedAt,
                  chatQueue.cancellationGeneration == cancellation else { return nil }
            var expected = settings, current = state.settings
            if let answer {
                guard answer.role == .coordinator, answer.inReplyTo == requestID,
                      answer.provenance == .externalAgentInformation else { return nil }
                if let binding = answer.nativeReplyBinding {
                    guard binding.accountID == settings.orchestratorAccountID, binding.requestThreadID == bound,
                          !local || binding.threadID == bound else { return nil }
                    expected.orchestratorThreadID = binding.threadID
                }
            }
            if local {
                (expected.orchestratorThreadID, current.orchestratorThreadID) = (bound, bound)
            }
            guard current.enabled, current == expected,
                  chatMessages.contains(where: {
                      $0.id == requestID && $0.role == .user && $0.provenance == .externalAgentInformation
                  }) else { return nil }
            return expected.orchestratorThreadID
        }
    }
}
