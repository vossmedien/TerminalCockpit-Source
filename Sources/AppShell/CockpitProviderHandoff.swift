import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    /// Compatibility entry points delegate every provider direction to the same transaction.
    func handTileToClaude(
        _ source: WorkspaceSession, reference _: ProjectSessionReference, accountID: AccountID,
        policy: SessionHandoffTurnPolicy, model: String? = nil, effort: String? = nil,
        expectedContext _: CodexHandoffContext? = nil,
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
    ) async throws {
        try await delegateRuntimeSwitch(source, to: .init(
            provider: .claude, accountID: accountID, model: model ?? ClaudeModelCatalog.defaultModel,
            reasoningEffort: effort ?? "medium",
        ), policy: policy, authorize: authorize)
    }

    func delegateRuntimeSwitch(
        _ source: WorkspaceSession, to target: SessionRuntimeTarget, policy: SessionHandoffTurnPolicy,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        let request = runtimeSwitchRequest(for: source)
        try await performRuntimeSwitch(
            source, request: request, from: request.runtimeTarget, to: target,
            options: .init(policy: policy), authorize: authorize,
        )
    }

    func switchTileToClaude(
        _ source: WorkspaceSession, accountID: AccountID, model: String? = nil, effort: String? = nil,
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
    ) async throws {
        try await delegateRuntimeSwitch(source, to: .init(
            provider: .claude, accountID: accountID, model: model ?? ClaudeModelCatalog.defaultModel,
            reasoningEffort: effort ?? "medium",
        ), policy: .interruptActiveTurn, authorize: authorize)
    }

    func handOpenCodeTile(
        _ source: WorkspaceSession, to target: SessionRuntimeTarget, effort _: String,
        policy: SessionHandoffTurnPolicy, context _: CodexHandoffContext?,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        try await delegateRuntimeSwitch(source, to: target, policy: policy, authorize: authorize)
    }

    /// As for a Codex source: after its turn, at most five minutes (a goal may never pause).
    func awaitOpenCodeTurn(_ source: WorkspaceSession, authorize: @MainActor () throws -> Void) async throws {
        let deadline = Date().addingTimeInterval(300)
        while sidebarActivity(for: source) == .working, Date() < deadline {
            try authorize()
            try await Task.sleep(for: .seconds(5))
        }
    }

    func openCodeHandoffContext(_ source: WorkspaceSession) async -> CodexHandoffContext {
        let plan = WorkerChecklistText.openSteps(SessionChecklistMonitor.shared.lists[source.id])
        let thread = source.threadID
        let location = OpenCodeSessionSupport.handoffLocation(for: source.accountID, tile: source.id)
        return await Task.detached(priority: .userInitiated) {
            OpenCodeSessionSupport.handoffContext(
                threadID: thread, plan: plan, home: location.home, statePath: location.statePath,
            )
        }.value
    }

    static func blockedGoalNote(_ state: CodexThreadGoalState?, goal: String?) -> String {
        guard state == .blocked, goal != nil else { return "" }
        return "\n\nDas native Codex-Goal stand beim Wechsel auf „blocked“. Es wird hier als /goal "
            + "fortgeführt. Prüfe zuerst im Verlauf und in den Checkpoints, was blockiert hat und ob "
            + "diese Grenze noch besteht; arbeite nur an tatsächlich freigegebenem Umfang weiter und "
            + "melde einen weiterhin bestehenden Blocker, statt ihn zu umgehen."
    }
}

extension WorkspaceSession {
    func switchedToClaude(
        accountID: AccountID, conversation: String, model: String, effort: String, accountName: String,
    ) -> WorkspaceSession {
        WorkspaceSession(
            id: id, threadID: conversation, projectID: projectID, accountID: accountID, project: project,
            session: Self.claudeTitle(session, model: model),
            account: accountName, model: model, reasoning: effort, permissions: permissions,
            memory: memory, computerUsePolicy: computerUsePolicy, path: path, activity: .starting,
            instructions: instructions, transcript: [.init(text: "$ claude --model \(model)", tone: .accent)],
            updatedAt: Date(), restoration: .none, handoffOrigin: handoffOrigin, provider: .claude,
        )
    }
}

extension WorkspaceSession {
    /// "Codex · gpt-6-astra" names a tile after its model, not its work, and a bare "Codex" is the
    /// name the session catalog falls back to; a name the user gave keeps words with spaces and stays.
    static func isGeneratedCodexTitle(_ title: String) -> Bool {
        if title == "Codex" {
            return true
        }
        let prefix = "Codex · "
        guard title.hasPrefix(prefix) else { return false }
        let model = title.dropFirst(prefix.count)
        return !model.isEmpty && !model.contains(" ")
    }

    /// A Claude tile's title: a generated Codex title follows the provider, any other name stays.
    static func claudeTitle(_ title: String, model: String) -> String {
        isGeneratedCodexTitle(title) ? "Claude · \(ClaudeSessionSupport.title(for: model))" : title
    }

    /// Codex snapshots describe the thread a tile ran before a handoff; a non-Codex tile's own model wins.
    func displayModel(live: String?, snapshot: String?) -> String {
        providerDescriptor.supportsCodexGoalProtocol ? live ?? snapshot ?? model : model
    }
}

/// A tile handoff that meets a disconnected native runtime waits for its reconnection instead of
/// ending at 0/1: on 24.10. (build 1665) every lead switch failed within 3–5 s while the coordinator was
/// paused after its own switch, and the same requests succeeded unchanged after its resume. Ceiling: one
/// bounded window (60 s, 5 s steps); a lasting outage stays a visible failure. A typed reconnect event
/// from the runtime is the upgrade path.
@MainActor
enum RuntimeSwitchReconnectWait {
    static func run(
        timeout: Duration, interval: Duration = .seconds(5), canContinue: () -> Bool,
        operation: () async throws -> Void,
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            do {
                try await operation()
                return
            } catch let error as OrchestrationError where error == .unavailable {
                guard canContinue(), ContinuousClock.now.advanced(by: interval) <= deadline else { throw error }
                CockpitOrchestrationLog.logger.notice("runtime switch waits for the native runtime to reconnect")
                try await Task.sleep(for: interval)
                // A late wake-up (a suspended app, a busy main actor) must not retry past the window.
                guard canContinue(), ContinuousClock.now <= deadline else { throw error }
            }
        }
    }
}
