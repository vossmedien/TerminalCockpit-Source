import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature
import PersistenceAPI
import SessionFeature
import VoiceInputFeature

extension CockpitRootView {
    /// The sheet only admits the exact manual choice; the app-owned runner starts it, also after a restart.
    func submitManualNewSessionTask(
        _ task: String, requestID: UUID, choice: NewSessionManualChoice, planStart: SessionPlanStart = .automatic,
        agentMode: NativeAgentMode? = nil, skipInterview: Bool? = nil,
    ) async throws -> String {
        let tileID = SessionID(rawValue: requestID)
        if let existing = workspaceSessions.first(where: { $0.id == tileID }) {
            return "Session bereits gestartet: \(existing.model) · \(existing.reasoning)."
        }
        let (manual, account) = choice.manualSelection
        let provider = manualNewSessionProvider(choice)
        let (request, project) = try prepareManualNewSessionTask(
            task, requestID: requestID, provider: provider, account: account, manual: manual,
        )
        let staged = CockpitSessionAgentModes.shared.takeDraftMode(requestID: requestID)
        let choiceMode: NativeAgentMode? = if case let .antigravity(agyChoice) = choice {
            agyChoice.agentMode
        } else if case let .claude(claudeChoice) = choice, claudeChoice.startsInPlan {
            .plan
        } else {
            nil
        }
        let choiceSkip: Bool? = if case let .antigravity(agyChoice) = choice {
            agyChoice.skipInterview
        } else {
            nil
        }
        let resolvedMode = agentMode ?? choiceMode ?? staged?.mode ?? (planStart == .plan ? .plan : .standard)
        let resolvedSkip = skipInterview ?? choiceSkip ?? staged?.skipInterview ?? false
        let effectivePlan = resolvedMode == .plan ? .plan : planStart
        let intent = OrchestrationChatMessage.SessionStart(
            projectID: project.id, projectName: project.name, projectPath: project.canonicalPath,
            provider: request.provider, accountID: account, manual: manual, planStart: effectivePlan,
            agentMode: resolvedMode, skipInterview: resolvedSkip,
        )
        // The durable intake is what survives a restart, but this start is the user's own choice:
        // without an orchestrator it runs now instead of waiting in an intake nobody processes.
        guard orchestration != nil else {
            return try await runManualNewSessionTask(task, id: requestID, intake: intent, manual: manual)
        }
        try await admitNewSessionIntent(task, requestID: requestID, intent: intent)
        return String(localized: "Aufgabe dauerhaft aufgenommen; Session startet im Hintergrund.", bundle: .main)
    }

    /// Re-checks the admitted choice and starts exactly the tile that carries the request ID.
    func runManualNewSessionTask(
        _ task: String, id: UUID, intake: OrchestrationChatMessage.SessionStart,
        manual: OrchestrationChatMessage.SessionStart.ManualSelection,
    ) async throws -> String {
        let tileID = SessionID(rawValue: id)
        if let existing = workspaceSessions.first(where: { $0.id == tileID }) {
            return "Session bereits gestartet: \(existing.model) · \(existing.reasoning)."
        }
        guard let provider = intake.provider, let account = intake.accountID else {
            throw NewSessionTaskRequest.Failure.missingSelection
        }
        let (request, project) = try prepareManualNewSessionTask(
            task, requestID: id, provider: provider, account: account, manual: manual,
        )
        guard project.id == intake.projectID, project.canonicalPath == intake.projectPath else {
            throw NewSessionTaskRequest.Failure.wrongProject
        }
        // The task is durable before the tile is: a restart that finds the tile also finds its task.
        let workerProvider = try WorkerProvider.requested(provider)
        let plan = await newSessionPlanChoice(intake.effectivePlanStart, task: request.task, project: project.name)
        let effectiveMode: NativeAgentMode = intake.effectiveAgentMode == .standard && plan.approval != nil
            ? .plan : intake.effectiveAgentMode
        stageManualFirstInput(request.task, for: tileID, provider: workerProvider)
        if plan.approval != nil || effectiveMode == .plan, [.codex, .deepseek].contains(workerProvider) {
            CockpitPlanStart.pendingCodexPlans.insert(tileID)
        }
        try await launchAndRememberManualTask(
            request.task, target: (provider, workerProvider, account), manual: manual, project: project, tile: tileID,
            options: (plan.approval != nil || effectiveMode == .plan, effectiveMode, intake.effectiveSkipInterview),
        )
        return "Session gestartet; Aufgabe zur nativen Annahme vorgemerkt.\n" + plan.reason
    }

    private func launchAndRememberManualTask(
        _ task: String,
        target: (provider: String, workerProvider: WorkerProvider, account: AccountID),
        manual: OrchestrationChatMessage.SessionStart.ManualSelection,
        project: PersistedProject,
        tile: SessionID,
        options: (startsInPlan: Bool, agentMode: NativeAgentMode, skipInterview: Bool),
    ) async throws {
        let previousMode = CockpitSessionAgentModes.shared.mode(for: tile)
        CockpitSessionAgentModes.shared.set(options.agentMode, for: tile)
        do {
            try await launchManualSession(
                task, provider: target.provider, account: target.account, manual: manual, project: project,
                tile: tile, startsInPlan: options.startsInPlan,
                agentMode: options.agentMode, skipInterview: options.skipInterview,
            )
        } catch {
            if !workspaceSessions.contains(where: { $0.id == tile }) {
                withdrawManualFirstInput(task, for: tile, provider: target.workerProvider)
                CockpitPlanStart.pendingCodexPlans.remove(tile)
                CockpitSessionAgentModes.shared.set(previousMode, for: tile)
            }
            throw error
        }
        CockpitLastSessionSettings.remember(.init(
            accountID: target.account, model: manual.model, reasoningEffort: manual.reasoning,
            permissions: manual.permissions, memory: manual.memory,
            provider: target.provider == "claude" ? CockpitLastSessionSettings.claudeProvider : nil,
        ), for: project.id)
    }

    private func launchManualSession(
        _ task: String, provider: String, account: AccountID,
        manual: OrchestrationChatMessage.SessionStart.ManualSelection,
        project: PersistedProject, tile: SessionID, startsInPlan: Bool,
        agentMode: NativeAgentMode = .standard, skipInterview: Bool = false,
    ) async throws {
        let directory = SessionWorkingDirectoryPath.canonicalURL(manual.workingDirectory)
        if provider == "antigravity" {
            let agyMode = agentMode == .standard && startsInPlan ? .plan : agentMode
            _ = try await launchAntigravityModeSession(
                AntigravityModeSessionChoice(
                    accountID: account, model: manual.model, effort: manual.reasoning,
                    permissions: manual.permissions, workingDirectory: manual.workingDirectory,
                    agentMode: agyMode, skipInterview: skipInterview,
                ),
                directory: directory, project: project, initialPrompt: task, reservedSessionID: tile,
            )
        } else if provider == "claude" {
            _ = try await launchClaudeSession(
                ClaudeSessionChoice(
                    accountID: account, model: manual.model, effort: manual.reasoning,
                    permissions: manual.permissions, workingDirectory: manual.workingDirectory,
                    startsInPlan: startsInPlan,
                ),
                directory: directory, project: project, firstMessage: task, reservedSessionID: tile,
                manualStart: true,
            )
        } else {
            _ = try await launchCodexSession(
                in: projectSessionDraft(for: project), workingDirectory: directory.path, accountID: account,
                selection: .init(model: manual.model, reasoningEffort: manual.reasoning),
                permissions: manual.permissions, memory: manual.memory, reservedSessionID: tile,
            )
        }
    }

    /// Idempotent, so a retried start never queues the same task twice. Claude's first message is
    /// written by its launch before the tile persists; only its goal is staged here.
    private func stageManualFirstInput(_ task: String, for tile: SessionID, provider: WorkerProvider) {
        if provider == .antigravity {
            return
        }
        guard [.codex, .deepseek].contains(provider) else {
            CockpitClaudeGoals.set(task, for: tile)
            return
        }
        let message = Self.workerFirstMessage(task, goal: task)
        guard CockpitWorkerLinks.shared.inputs[tile]?.contains(message) != true else { return }
        CockpitWorkerLinks.shared.queue(message, for: tile, sender: .orchestrator)
    }

    private func withdrawManualFirstInput(_ task: String, for tile: SessionID, provider: WorkerProvider) {
        if provider == .antigravity {
            return
        }
        if provider == .claude {
            CockpitClaudeGoals.set(nil, for: tile)
        } else {
            CockpitWorkerLinks.shared.removeInput(Self.workerFirstMessage(task, goal: task), for: tile)
        }
    }

    private func manualNewSessionProvider(_ choice: NewSessionManualChoice) -> String {
        switch choice {
        case let .codex(accountID, _, _, _, _):
            accountController.accounts.first(where: { $0.id == accountID })?.usageProvider == .deepseek
                ? "deepseek" : "codex"
        case .claude:
            "claude"
        case .antigravity:
            "antigravity"
        }
    }

    private func prepareManualNewSessionTask(
        _ task: String, requestID: UUID, provider: String, account: AccountID,
        manual: OrchestrationChatMessage.SessionStart.ManualSelection,
    ) throws -> (NewSessionTaskRequest, PersistedProject) {
        let directory = SessionWorkingDirectoryPath.canonicalURL(manual.workingDirectory)
        guard let project = sessionProject(for: directory) else {
            throw NewSessionTaskSubmissionFailure(
                message: NewSessionTaskRequest.Failure.wrongProject.localizedDescription, canAmend: true,
            )
        }
        do {
            let request = try NewSessionTaskRequest(
                id: requestID, projectID: project.id, projectName: project.name,
                projectPath: project.canonicalPath, provider: provider, task: task,
            )
            _ = try scopeWorkPermit(SessionID(rawValue: requestID), project.id)
            try CockpitAccountWorkReserve.shared.requireWork(account)
            return (request, project)
        } catch {
            // This preflight precedes every launch effect. A later unknown failure stays immutable.
            throw NewSessionTaskSubmissionFailure(message: error.localizedDescription, canAmend: true)
        }
    }

    func startNewSessionDictation(_ request: PendingModelSelection) {
        guard requirePrimaryWindow(), pendingModelSelection?.id == request.id,
              voiceInputController.phase == .idle
              || (voiceInputController.target == .newSessionDraft(request.id) && voiceInputController.phase == .failed)
        else { return }
        Task {
            guard pendingModelSelection?.id == request.id else { return }
            await voiceInputController.start(
                target: .newSessionDraft(request.id),
                localeIdentifier: preferredVoiceLocaleIdentifier.isEmpty ? nil : preferredVoiceLocaleIdentifier,
                recognitionContext: .init(
                    projectName: request.session.project,
                    workingDirectoryPath: request.session.path,
                    customTerms: VoiceInputCustomVocabulary.terms(from: voiceCustomTerms),
                    prefersPreciseLocalTranscription: LiveDictationPolicy.transcribesAgain(
                        precise: usesPreciseLocalTranscription, liveTextVisible: true,
                    ),
                ),
            )
        }
    }
}

extension NewSessionManualChoice {
    /// The persisted form of exactly this choice; Claude has no memory pack.
    var manualSelection: (OrchestrationChatMessage.SessionStart.ManualSelection, AccountID) {
        switch self {
        case let .codex(account, selection, permissions, memory, directory):
            (.init(
                model: selection.model.model, reasoning: selection.reasoningEffort,
                permissions: permissions, memory: memory, workingDirectory: directory,
            ), account)
        case let .claude(choice):
            (.init(
                model: choice.model, reasoning: choice.effort, permissions: choice.permissions,
                memory: .disabled, workingDirectory: choice.workingDirectory,
            ), choice.accountID)
        case let .antigravity(choice):
            (.init(
                model: choice.model, reasoning: choice.effort, permissions: choice.permissions,
                memory: .disabled, workingDirectory: choice.workingDirectory,
            ), choice.accountID)
        }
    }
}
