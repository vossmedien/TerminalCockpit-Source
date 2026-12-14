import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import TerminalSwiftTermAdapter

extension CockpitClaudeFirstMessages {
    static func isPending(_ sessionID: SessionID, defaults: UserDefaults = .cockpit) -> Bool {
        all(defaults)[sessionID.rawValue.uuidString] != nil
    }

    /// Without a conversation, a queued handover goes to a fresh start under the same ID again,
    /// with its full attempt budget. Returns whether that applies.
    static func rearms(_ sessionID: SessionID, _ canResume: Bool) -> Bool {
        guard !canResume, isPending(sessionID) else { return false }
        lastAttempt[sessionID] = nil
        attempts[sessionID] = nil
        return true
    }
}

extension CockpitRootView {
    /// Rearms the queued handover of a never-started tile and ends a hung process the persistent
    /// host still keeps for it without an attached tile: a reopen would otherwise reattach that
    /// process (still in a first-run dialog) instead of starting fresh. Nothing is lost: the tile
    /// never had a conversation. An attached process is never touched here.
    /// A restore that will not start (`starts` false, e.g. a phone instruction) leaves the process alone.
    func redeliveryPrepared(_ session: WorkspaceSession, _ state: ClaudeResumeState, _ starts: Bool) async -> Bool {
        guard CockpitClaudeFirstMessages.rearms(session.id, state.canResume) else { return false }
        guard starts else { return true }
        let key = "session-\(session.id.rawValue.uuidString)"
        await Task.detached(priority: .userInitiated) {
            guard let host = TerminalHostClient.bundled() else { return }
            for signal in [SIGTERM, SIGKILL] {
                guard let hosted = try? host.sessionsIfPresent()?.first(where: { $0.key == key }),
                      !hosted.attached else { return }
                try? host.signal(key: key, signal)
                for _ in 0 ..< 25 {
                    try? await Task.sleep(for: .milliseconds(200))
                    if (try? host.sessionsIfPresent()?.contains { $0.key == key }) != true {
                        return
                    }
                }
            }
        }.value
        return true
    }

    /// A Claude tile from a handoff that never reached its first turn: its handover is still queued
    /// and no conversation exists on disk (17.10.2026: tiles held by Claude's first-run dialog).
    /// Restart and switch may then start it fresh and deliver the same handover once more.
    func claudeHandoffAwaitsFirstTurn(_ session: WorkspaceSession) async -> Bool {
        guard session.isClaudeSession, CockpitClaudeFirstMessages.isPending(session.id),
              let conversation = session.threadID.flatMap(UUID.init(uuidString:)) else { return false }
        let state = await ClaudeResumeState.read(
            sessionID: conversation, directory: URL(fileURLWithPath: session.path),
            configurationDirectory: ClaudeAccountsController.shared.configurationDirectory(for: session.accountID),
        )
        return !state.canResume
    }

    /// Unchanged target, but the tile never got there: stop it and start the same conversation fresh.
    func redeliverClaudeHandoff(
        _ source: WorkspaceSession, authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        CockpitOrchestrationLog.logger.notice(
            "claude handoff redelivery: fresh start for \(source.id.rawValue.uuidString, privacy: .public)",
        )
        try await relaunchClaude(source, model: source.model, effort: source.reasoning, authorize: authorize)
    }

    /// The target is unchanged; only a tile that never reached it is started again.
    func unchangedBulkSession(
        _ source: WorkspaceSession, changes: BulkRuntimeControlRequest, current: SessionRuntimeTarget,
        target: SessionRuntimeTarget, authorize: @escaping @MainActor @Sendable () throws -> Void,
        policyVersionWillChange: () -> Void,
    ) async throws -> BulkRuntimeControlReceipt {
        if await claudeHandoffAwaitsFirstTurn(source) {
            try await redeliverClaudeHandoff(source, authorize: authorize)
            return .init(
                subject: .session(source.id),
                outcome: .applied,
                source: current,
                target: target,
                observed: current,
            )
        }
        await rememberBulkModelChoice(source, changes: changes, policyVersionWillChange: policyVersionWillChange)
        return .init(
            subject: .session(source.id),
            outcome: .unchanged,
            source: current,
            target: target,
            observed: current,
        )
    }

    /// The return to the origin thread when Claude never started: that thread is unchanged and complete.
    func neverStartedClaudeReturnContext(_ source: WorkspaceSession) -> CodexHandoffContext {
        .init(visibleHistory: [], goal: nil, lastPlan: """
        Rückkehr aus einer Claude-Übergabe für „\(source.project) · \(source.session)“, die nie begonnen hat:
        Claude hat keine Konversation angelegt und nichts ausgeführt. Dieser Thread ist unverändert die
        maßgebliche Quelle. Setze die bereits autorisierte Arbeit hier fort; bestehende Freigaben,
        Nutzerpausen und offene Entscheidungen gelten weiter.
        """)
    }
}
