import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    func prepareRuntimeSwitchPreview(
        _ request: PendingSessionHandoff, target: SessionRuntimeTarget, options: RuntimeSwitchOptions,
    ) async throws -> RuntimeSwitchPreview {
        let source = request.current
        let mode = RuntimeSwitchPreviewMode.resolve(request: request, target: target, options: options)
        if let own = try await ownConversationPreview(source, target: target, mode: mode, policy: options.policy) {
            return own
        }
        guard let commands = sessionCommands, let reference = request.reference else {
            throw SessionCommandError.missingThreadID
        }
        guard reference.threadID == source.threadID, reference.account.id == source.accountID else {
            throw RuntimeSwitchPreviewError.sourceNotCurrent
        }
        if mode == .nativeHistory, request.runtimeTarget.provider == .codex, target.provider == .codex,
           request.runtimeTarget.accountID != target.accountID {
            let goal = try await commands.readThreadGoal(accountID: source.accountID, threadID: reference.threadID)
            // The same native history is retained; no paginated summary is imported or required.
            return .init(
                sourceBinding: .init(source), target: target, mode: mode,
                context: .init(
                    visibleHistory: [], goal: SessionCommandCoordinator.continuableObjective(goal), lastPlan: nil,
                ), validationContext: nil, nativeGoal: goal, claudeRevision: nil, archive: nil, archivePath: "",
                observedPlan: nil, pendingQuestion: handoffQuestions(for: source), capturedAt: Date(),
            )
        }
        if mode == .independentCopy || (request.sourceIsActive && options.policy == .waitForCompletion) {
            try await commands.waitForHandoffPreview(reference)
        }
        let raw = try await commands.readSummaryContext(
            accountID: source.accountID, threadID: reference.threadID, limits: previewLimits(mode, options: options),
        )
        let goal = try await commands.readThreadGoal(accountID: source.accountID, threadID: reference.threadID)
        let questions = handoffQuestions(for: source)
        CockpitOrchestrationLog.logger.notice(
            "runtime preview captured: messages=\(raw.visibleHistory.count) goal=\(goal != nil)",
        )
        let context = options.startsNewSession && mode == .boundedHandoff ? raw
            : codexPreviewContext(raw, source: source, mode: mode, goal: goal, questions: questions)
        return .init(
            sourceBinding: .init(source), target: target, mode: mode, context: context, validationContext: raw,
            nativeGoal: goal, claudeRevision: nil, archive: nil, archivePath: "",
            observedPlan: raw.lastPlan, pendingQuestion: questions, capturedAt: Date(),
        )
    }

    func validateRuntimeSwitchPreview(
        _ preview: RuntimeSwitchPreview, source: WorkspaceSession, target: SessionRuntimeTarget,
        options: RuntimeSwitchOptions,
    ) async throws {
        guard preview.matches(source, target: target, pendingQuestion: handoffQuestions(for: source)),
              let current = workspaceSessions.first(where: { $0.id == source.id }),
              preview.matches(current, target: target, pendingQuestion: handoffQuestions(for: current))
        else {
            let binding = preview.sourceBinding == RuntimeSwitchSourceBinding(source)
            let questions = preview.pendingQuestion == handoffQuestions(for: source)
            CockpitOrchestrationLog.logger.notice(
                "runtime preview rejected: binding=\(binding) target=\(preview.target == target) question=\(questions)",
            )
            throw RuntimeSwitchPreviewError.sourceChanged
        }
        if let unchanged = try await ownConversationUnchanged(preview, source: source, target: target) {
            guard unchanged else { throw RuntimeSwitchPreviewError.sourceChanged }
        } else if preview.mode == .nativeHistory, preview.validationContext == nil,
                  target.provider == .codex, !source.isClaudeSession,
                  preview.sourceBinding.accountID != target.accountID {
            guard let commands = sessionCommands, let thread = source.threadID,
                  try await commands.readThreadGoal(accountID: source.accountID, threadID: thread) == preview.nativeGoal
            else { throw RuntimeSwitchPreviewError.sourceChanged }
        } else {
            guard let commands = sessionCommands, let thread = source.threadID else {
                throw SessionCommandError.missingThreadID
            }
            let raw = try await commands.readSummaryContext(
                accountID: source.accountID, threadID: thread, limits: previewLimits(preview.mode, options: options),
            )
            let goal = try await commands.readThreadGoal(accountID: source.accountID, threadID: thread)
            guard raw == preview.validationContext, goal == preview.nativeGoal else {
                logPreviewMismatch(raw, expected: preview.validationContext, goalMatches: goal == preview.nativeGoal)
                throw RuntimeSwitchPreviewError.sourceChanged
            }
        }
        guard let afterRead = workspaceSessions.first(where: { $0.id == source.id }),
              preview.matches(afterRead, target: target, pendingQuestion: handoffQuestions(for: afterRead))
        else {
            CockpitOrchestrationLog.logger.notice("runtime preview rejected: source changed during native reads")
            throw RuntimeSwitchPreviewError.sourceChanged
        }
        try Task.checkCancellation()
    }

    /// Claude and OpenCode keep their own conversation; nil for a Codex thread.
    private func ownConversationPreview(
        _ source: WorkspaceSession, target: SessionRuntimeTarget, mode: RuntimeSwitchPreviewMode,
        policy: SessionHandoffTurnPolicy,
    ) async throws -> RuntimeSwitchPreview? {
        if source.isClaudeSession {
            return try await prepareClaudeSwitchPreview(source, target: target, mode: mode, policy: policy)
        }
        guard Self.isOpenCodeHandoff(source, target: target, mode: mode) else { return nil }
        if policy == .waitForCompletion {
            try await awaitOpenCodeTurn(source) { try Task.checkCancellation() }
        }
        let context = await openCodeHandoffContext(source)
        // A new target thread with goal and plan only, never the native history.
        return .init(
            sourceBinding: .init(source), target: target, mode: .boundedHandoff, context: context,
            validationContext: context, nativeGoal: nil, claudeRevision: nil, archive: nil, archivePath: "",
            observedPlan: context.lastPlan, pendingQuestion: handoffQuestions(for: source), capturedAt: Date(),
        )
    }

    /// Whether a Claude or OpenCode source still reads as previewed; nil for a Codex thread.
    private func ownConversationUnchanged(
        _ preview: RuntimeSwitchPreview, source: WorkspaceSession, target: SessionRuntimeTarget,
    ) async throws -> Bool? {
        if let revision = preview.claudeRevision {
            return try await claudePreviewRevision(source) == revision
        }
        guard Self.isOpenCodeHandoff(source, target: target, mode: preview.mode) else { return nil }
        return await openCodeHandoffContext(source) == preview.validationContext
    }

    /// An OpenCode tile handed to another provider; its copy and model changes keep their own paths.
    private static func isOpenCodeHandoff(
        _ source: WorkspaceSession, target: SessionRuntimeTarget, mode: RuntimeSwitchPreviewMode,
    ) -> Bool {
        source.isOpenCodeSession && mode != .independentCopy && target.provider != .openCode
    }

    private func logPreviewMismatch(
        _ raw: CodexHandoffContext, expected: CodexHandoffContext?, goalMatches: Bool,
    ) {
        // Metadata only: identify the failed boundary without logging conversation text.
        let ids = raw.visibleHistory.map(\.id) == expected?.visibleHistory.map(\.id)
        let content = raw.visibleHistory == expected?.visibleHistory
        let coverage = raw.coverage == expected?.coverage
        let summary = raw.goal == expected?.goal && raw.lastPlan == expected?.lastPlan
        let omissions = raw.omittedMessageCount == expected?.omittedMessageCount
        CockpitOrchestrationLog.logger.notice(
            """
            runtime preview rejected: ids=\(ids) content=\(content) coverage=\(coverage) \
            goal=\(goalMatches) summary=\(summary) omissions=\(omissions)
            """,
        )
    }

    private func prepareClaudeSwitchPreview(
        _ source: WorkspaceSession, target: SessionRuntimeTarget, mode: RuntimeSwitchPreviewMode,
        policy: SessionHandoffTurnPolicy,
    ) async throws -> RuntimeSwitchPreview {
        if mode == .independentCopy || (mode == .boundedHandoff && policy == .waitForCompletion) {
            try await waitForClaudeHandoffSnapshot(source)
        }
        let revision = try await claudePreviewRevision(source)
        let questions = handoffQuestions(for: source)
        let archive: ClaudeHandoffArchive.Result?
        let context: CodexHandoffContext
        if mode == .boundedHandoff, target.provider != .claude,
           CockpitProviderOrigins.origin(for: source.id)?.accountID == target.accountID,
           await claudeHandoffAwaitsFirstTurn(source) {
            archive = nil
            context = neverStartedClaudeReturnContext(source)
        } else if mode == .independentCopy || (mode == .boundedHandoff && target.provider != .claude) {
            let captured = try await archiveClaudeContext(source)
            archive = captured
            context = mode == .independentCopy
                ? independentClaudeContext(from: source, archive: captured).context
                : migrationContext(captured, source: source, target: RuntimeProviderCatalog.title(target.provider))
        } else {
            archive = nil
            context = await claudeHandoffContext(for: source)
        }
        guard try await claudePreviewRevision(source) == revision, handoffQuestions(for: source) == questions
        else { throw RuntimeSwitchPreviewError.sourceChanged }
        try Task.checkCancellation()
        return .init(
            sourceBinding: .init(source), target: target, mode: mode, context: context, validationContext: nil,
            nativeGoal: nil, claudeRevision: revision, archive: archive,
            archivePath: archive?.archiveDirectory.path ?? "",
            observedPlan: WorkerChecklistText.openSteps(SessionChecklistMonitor.shared.lists[source.id]),
            pendingQuestion: questions,
            capturedAt: Date(),
        )
    }

    func claudePreviewRevision(_ source: WorkspaceSession) async throws -> String {
        guard let conversation = source.threadID.flatMap(UUID.init(uuidString:)) else {
            throw SessionCommandError.missingThreadID
        }
        let directory = URL(fileURLWithPath: source.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: source.accountID)
        return try await Task.detached(priority: .utility) {
            try ClaudeTranscriptRevision.readOrAbsent(
                sessionID: conversation,
                directory: directory,
                configuration: configuration,
            )
        }.value
    }

    private func codexPreviewContext(
        _ raw: CodexHandoffContext, source: WorkspaceSession, mode: RuntimeSwitchPreviewMode,
        goal: CodexThreadGoalSnapshot?, questions: String?,
    ) -> CodexHandoffContext {
        let native = raw.withGoal(SessionCommandCoordinator.continuableObjective(goal))
        guard mode == .independentCopy else { return native }
        let state = (goal?.state.rawValue ?? "kein bestätigtes natives Goal")
            + (goal?.tokenBudget.map { "; Tokenbudget: \($0)" } ?? "")
        return IndependentHandoffContext.make(
            context: native, sourceTitle: "\(source.project) · \(source.session)",
            sourceThreadID: source.threadID ?? "", sourcePath: source.path, goalState: state,
            pendingQuestion: questions,
        )
    }

    private func previewLimits(_ mode: RuntimeSwitchPreviewMode, options: RuntimeSwitchOptions) -> CodexHandoffLimits {
        mode == .boundedHandoff && options.startsNewSession
            ? .init() : .init(maximumMessages: 16, maximumCharacters: 20000)
    }
}
