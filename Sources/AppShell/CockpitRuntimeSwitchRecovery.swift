import AccountRuntimeAdapter
import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature

extension CockpitRootView {
    /// This runs before ordinary workspace restoration, never after a second writer was launched.
    func recoverInterruptedRuntimeSwitches() async {
        guard isPrimaryWindow else { return }
        configureRuntimeSwitchInputAuthorization()
        do {
            let store = RuntimeSwitchTransactionStore.shared
            let pending = try await store.pending()
            let failures = await store.failures
            CockpitRuntimeSwitchTransactions.held.formUnion(pending.map(\.intent.source.id))
            CockpitRuntimeSwitchTransactions.held.formUnion(failures.keys)
            // Under the launch hold the interrupted tiles stay held (no explicit open races a second
            // writer), and the rollback with its goal resume and turn continuation waits for release.
            let deferred = recoveryDecisionGate.holdsAutomaticWork
            CockpitRuntimeSwitchTransactions.rollbackDeferred = deferred
            if !deferred {
                for transaction in pending {
                    await settleHeldRuntimeSwitch(transaction)
                }
                await repairRolledBackClaudeBindings(store: store)
            }
            CockpitRuntimeSwitchTransactions.bootstrapped = true
            if !failures.isEmpty {
                projectNotice = ProjectNotice(
                    title: "Wechseljournal nicht lesbar",
                    message: "Betroffene Kacheln bleiben bis zur Klärung gestoppt.",
                )
            }
        } catch {
            projectNotice = ProjectNotice(
                title: "Wechselwiederherstellung nicht verfügbar",
                message: error.localizedDescription,
            )
        }
    }

    /// A rolled-back switch restored its source, then a status line of the ended target put the
    /// target's conversation back on it: an account with a conversation it does not hold. No reopen
    /// or waiting report matches that tile, so it goes back to the source the rollback restored.
    private func repairRolledBackClaudeBindings(store: RuntimeSwitchTransactionStore) async {
        var changed = false
        for session in workspaceSessions where session.isClaudeSession
            && runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true {
            guard let latest = try? await store.latest(sessionID: session.id),
                  let conversation = Self.rolledBackSource(of: session, after: latest)?.threadID,
                  !claudeConversationIsOwn(session) else { continue }
            CockpitOrchestrationLog.logger.notice(
                "tile \(session.id.rawValue, privacy: .public) back on its rolled-back source binding",
            )
            let repaired = session.showingClaudeConversation(conversation).awaitingRestoration()
            replaceWorkspaceSession(repaired)
            runtimeStore.runtime(for: session.id)?.updateDescriptor(repaired)
            changed = true
        }
        if changed {
            _ = await persistSessionsAndTiles()
        }
    }

    /// A conversation that began on this account after all (opened from such a tile) is real work.
    private func claudeConversationIsOwn(_ session: WorkspaceSession) -> Bool {
        guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)) else { return false }
        return ClaudeTranscriptStore.transcriptExists(
            sessionID: conversation, workingDirectory: URL(fileURLWithPath: session.path),
            configurationDirectory: ClaudeAccountsController.shared.configurationDirectory(for: session.accountID),
        )
    }

    /// The source to return to: the tile has that source's account and that transaction's target
    /// conversation, and the target ran on another account, so the pair belongs to no transcript.
    nonisolated static func rolledBackSource(
        of session: WorkspaceSession, after transaction: RuntimeSwitchTransaction,
    ) -> PersistedSessionReference? {
        let source = transaction.intent.source
        guard transaction.phase == .rolledBack, let target = transaction.target,
              source.accountID == session.accountID, target.accountID != session.accountID,
              source.threadID != nil, source.threadID != session.threadID,
              target.threadID == session.threadID else { return nil }
        return source
    }

    func rollBackRuntimeSwitch(
        _ transaction: RuntimeSwitchTransaction, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws {
        let source = adapter.source
        try requireRuntimeSwitchBinding(transaction, source: source)
        CockpitRuntimeSwitchTransactions.inputAuthorizations[transaction.intent.inputID] = nil
        await rejectUnsentRuntimeSwitchPackage(transaction)
        if let text = transaction.handoff?.startPrompt {
            CockpitWorkerLinks.shared.removeInput(text, for: source.id)
        }
        // Closing an exact owned writer remains permitted under STOP and exhausted reserve.
        if let reference = transaction.target {
            let target = runtimeSwitchSession(
                reference, template: source, provider: transaction.intent.target.provider,
            )
            try await stopRuntimeSwitchWriter(target, transaction: transaction, adapter: adapter)
        }
        try await stopRuntimeSwitchWriter(source, transaction: transaction, adapter: adapter)
        try requireRuntimeSwitchBinding(transaction, source: source)
        replaceWorkspaceSession(source.awaitingRestoration())
        runtimeStore.runtime(for: source.id)?.updateDescriptor(source.awaitingRestoration())
        runtimeStore.invalidateStoppedLaunch(source.id)
        guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
        guard !CockpitManualGoalPauses.holds(source) else { return }
        // After an app restart the caller's grant is gone: the source stays stopped for the regular
        // restore, but the goal this switch paused is still restored under STOP and reserve.
        try await restartRolledBackSource(transaction, adapter: adapter)
    }

    /// Starts the restored source again where the switch found it running.
    private func restartRolledBackSource(
        _ transaction: RuntimeSwitchTransaction, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws {
        let source = adapter.source
        // A failed switch never leaves its tile stopped (TC#123): a source at its reserve, why most
        // switches leave the limit, starts again with its goal paused and its turn not continued. The
        // reserve's input block holds, and the limit switch may still move it (`pausedAtReserve`).
        let reserveFree = CockpitAccountWorkReserve.shared.blocked[source.accountID] == nil
        let live = (try? adapter.check()) != nil
        let gate = { @MainActor @Sendable in
            _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            try requireRuntimeSwitchLiveTarget(source, reserve: reserveFree)
        }
        let continues = reserveFree && adapter.sourceTurnCutOff
        if live, transaction.intent.sourceWasRunning {
            if !reserveFree {
                await protectSessionAtWorkReserve(source)
            }
            try await launchRuntimeSwitchTarget(source, resumes: true, continuesTurn: continues) {
                try adapter.check()
                try gate()
            }
        }
        guard reserveFree else {
            // Only work this switch held owes the limit switch; a resting or user-paused source stays put.
            let paused = transaction.goal?.codexSnapshot.map { [.active, .usageLimited].contains($0.state) } ?? false
            if paused || adapter.sourceTurnCutOff {
                CockpitAccountWorkReserve.shared.pausedAtReserve.insert(source.id)
            }
            return
        }
        try await resumeRuntimeSwitchPausedGoal(transaction, source: source, gate: gate)
        if live, transaction.intent.sourceWasRunning, continues {
            continueRolledBackTurn(source)
        }
    }

    /// The cut-off turn goes on once, as after a restart; OpenCode got the notice as its start prompt,
    /// and a Codex turn with a native goal goes on through that goal's resume.
    private func continueRolledBackTurn(_ source: WorkspaceSession) {
        if source.isClaudeSession {
            continueInterruptedClaudeTurn(source.id)
        } else if source.providerDescriptor.supportsCodexGoalProtocol {
            continueInterruptedCodexTurn(source.id)
        }
    }

    /// Only the goal quiesce paused: same native identity, captured active or usage-limited, now paused.
    /// Observed natively instead of an in-memory flag, so it also holds after a restart.
    private func resumeRuntimeSwitchPausedGoal(
        _ transaction: RuntimeSwitchTransaction, source: WorkspaceSession,
        gate: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        guard source.providerDescriptor.supportsCodexGoalProtocol,
              let expected = transaction.goal?.codexSnapshot, [.active, .usageLimited].contains(expected.state),
              let thread = source.threadID, let commands = sessionCommands else { return }
        try gate()
        guard let current = try await commands.readThreadGoal(accountID: source.accountID, threadID: thread),
              current.state == .paused, current.createdAt == expected.createdAt,
              current.objective == expected.objective, current.tokenBudget == expected.tokenBudget else { return }
        _ = try await commands.resumePausedThreadGoal(
            accountID: source.accountID, threadID: thread, expectedGoal: expected, origin: .automatic,
            authorize: { try await MainActor.run { try gate() } },
        )
    }

    private func stopRuntimeSwitchWriter(
        _ candidate: WorkspaceSession, transaction: RuntimeSwitchTransaction, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws {
        try requireRuntimeSwitchBinding(transaction, source: adapter.source)
        if let runtime = runtimeStore.runtime(for: candidate.id), runtime.lifecycle.isRunning {
            guard [transaction.intent.source, transaction.target].compactMap(\.self).contains(where: {
                $0.accountID == runtime.accountID && $0.threadID == runtime.threadID
            }) else { throw RuntimeJournalError.bindingChanged }
            // One logical tile has one local lifecycle, even before its descriptor was published.
            try await runtime.lifecycle.stop()
        }
        try await CockpitPersistentTerminals.stopRetainedFrontend(for: candidate)
        try await endSessionServerIfPresent(candidate)
        let runtime = runtimeStore.runtime(for: candidate.id)
        let bound = [transaction.intent.source, transaction.target].compactMap(\.self).first {
            $0.accountID == runtime?.accountID && $0.threadID == runtime?.threadID
        }.map { runtimeSwitchSession($0, template: adapter.source) }
        try await requireRuntimeSwitchWritersAbsent(candidate, stoppedReplacement: bound) {
            try requireRuntimeSwitchBinding(transaction, source: adapter.source)
        }
    }
}
