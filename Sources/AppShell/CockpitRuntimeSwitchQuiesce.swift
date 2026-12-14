import CodexAPI
import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    func quiesceRuntimeSwitch(
        _ transaction: RuntimeSwitchTransaction, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws -> RuntimeHandoffFile {
        let source = adapter.source
        // The Codex model port serializes its existing writer, including wait/interrupt policy.
        // It neither transfers a conversation nor creates a competing provider runtime.
        if adapter.usesNativeModelMutation(transaction) {
            return try await writeRuntimeHandoffPackage(source, transaction: transaction, goal: transaction.goal)
        }
        if transaction.intent.turnPolicy == .waitForCompletion {
            let deadline = ContinuousClock.now.advanced(by: .seconds(300))
            while sidebarActivity(for: source) == .working {
                try adapter.authorize(transaction)
                guard ContinuousClock.now < deadline else { throw SessionHandoffError.waitTimedOut }
                try await Task.sleep(for: .seconds(1))
            }
        }
        try adapter.authorize(transaction)
        let before = try await runtimeHandoffGoal(source)
        guard before == transaction.goal else { throw SessionHandoffError.sourceChanged }
        adapter.sourceTurnCutOff = sidebarActivity(for: source).isBusy
        if source.isOpenCodeSession {
            RuntimeJournalCapture.switching.insert(source.id)
        }
        defer { RuntimeJournalCapture.switching.remove(source.id) }
        try await captureOpenCodeSourceBeforeStop(source)
        try await stopSessionFrontend(source)
        adapter.transition?.recordSourceStop()
        try await endSessionServerIfPresent(source)
        try adapter.authorize(transaction)
        try await requireRuntimeSwitchWritersAbsent(source) { try adapter.authorize(transaction) }
        try await pauseRuntimeSwitchGoal(transaction, adapter: adapter)
        return try await writeRuntimeHandoffPackage(source, transaction: transaction, goal: transaction.goal)
    }

    /// An OpenCode source's history is only readable through its own tile service, and a read never
    /// starts one (F2, 17.11.2026). A first read proves that service answers before anything changes;
    /// then the turn is ended and read again while the service still runs. Either read failing ends the
    /// switch with the source still running (a failing second read leaves only the turn interrupted).
    /// Maintenance reads pause for the source until the stop; the handoff package then takes this capture.
    private func captureOpenCodeSourceBeforeStop(_ source: WorkspaceSession) async throws {
        guard source.isOpenCodeSession, let thread = source.threadID else { return }
        _ = try await captureFreshRuntimeJournal(source)
        await interruptOpenCodeTurn(source, thread: thread, home: openCodeHomeOverride, account: source.accountID)
        _ = try await captureFreshRuntimeJournal(source)
    }

    private func pauseRuntimeSwitchGoal(
        _ transaction: RuntimeSwitchTransaction, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws {
        let source = adapter.source
        guard source.providerDescriptor.supportsCodexGoalProtocol,
              let original = transaction.goal, let expected = original.codexSnapshot,
              let commands = sessionCommands, let thread = source.threadID else { return }
        let current = try await commands.readThreadGoal(accountID: source.accountID, threadID: thread)
        guard let current, current.createdAt == expected.createdAt, current.objective == expected.objective,
              current.tokenBudget == expected.tokenBudget,
              current.state == expected.state || (expected.state == .active && current.state == .paused)
        else { throw SessionHandoffError.sourceChanged }
        if [.active, .usageLimited].contains(current.state) {
            guard !CockpitManualGoalPauses.holds(source), try await commands.pauseActiveThreadGoal(
                accountID: source.accountID, threadID: thread, expectedGoal: current,
                authorize: { try await MainActor.run { try adapter.authorize(transaction) } },
            ) else { throw SessionHandoffError.sourceChanged }
        }
    }

    func requireRuntimeSwitchWritersAbsent(
        _ source: WorkspaceSession, stoppedReplacement: WorkspaceSession? = nil,
        check: @MainActor () throws -> Void,
    ) async throws {
        try check()
        guard runtimeStore.runtime(for: source.id)?.lifecycle.isRunning != true else {
            throw NativeControlError("Die ursprüngliche Laufzeit ist noch aktiv.")
        }
        if source.providerDescriptor.supportsCodexGoalProtocol {
            _ = try await requireStoppedAccountProcesses(source, stoppedReplacement: stoppedReplacement, check: check)
            return
        }
        let key = switch source.provider {
        case .claude:
            "session-\(source.id.rawValue.uuidString)"
        case .antigravity:
            source.id.rawValue.uuidString.lowercased()
        default:
            "codex-cli-\(source.accountID.rawValue)-\(source.id.rawValue)"
        }
        let host = await Task.detached { CockpitResourceHostObservation.read() }.value
        try check()
        switch host {
        case .absent: return
        case let .available(inventory) where inventory.peerIdentity.isCurrent
            && !inventory.sessions.contains(where: { $0.key == key }): return
        default: throw NativeControlError(
                "Der native Ziel-/Quellprozess ist nicht bestätigt beendet; kein zweiter Writer gestartet.",
            )
        }
    }
}

extension RuntimeHandoffGoal {
    var codexSnapshot: CodexThreadGoalSnapshot? {
        guard let state = CodexThreadGoalState(rawValue: state) else { return nil }
        return .init(objective: objective, state: state, tokenBudget: tokenBudget, createdAt: nativeCreatedAt)
    }
}
