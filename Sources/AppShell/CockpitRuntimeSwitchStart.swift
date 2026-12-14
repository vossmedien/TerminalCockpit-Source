import AccountRuntimeAdapter
import CodexAPI
import CoreDomain
import Foundation
import OpenCodeAdapter
import PersistenceAPI
import SessionFeature

extension CockpitRootView {
    func startRuntimeSwitch(
        _ transaction: RuntimeSwitchTransaction, adapter: CockpitRuntimeSwitchAdapter,
        checkpoint: @escaping @MainActor (PersistedSessionReference) async throws -> Void,
    ) async throws {
        guard let handoff = transaction.handoff else { throw RuntimeSwitchTransactionError.invalidState }
        try adapter.authorize(transaction)
        guard !adapter.usesNativeModelMutation(transaction) else {
            return try await changeNativeRuntimeSwitchModel(transaction, adapter: adapter, checkpoint: checkpoint)
        }
        let (reference, resumes) = try await prepareRuntimeSwitchTarget(transaction, adapter: adapter)
        try adapter.authorize(transaction)
        try await checkpoint(reference)
        let targetProvider = transaction.intent.target.provider
        let target = runtimeSwitchSession(reference, template: adapter.source, provider: targetProvider)
        try adapter.transition?.recordTarget(target, replacing: adapter.source)
        replaceWorkspaceSession(target)
        guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
        if !transaction.intent.activatesTarget {
            runtimeStore.runtime(for: transaction.intent.source.id)?.updateDescriptor(target)
            runtimeStore.invalidateStoppedLaunch(target.id)
            return
        }
        // Also the handoff package's delivery authorization (`enqueueRuntimeSwitchPackage`).
        let authorize: @MainActor @Sendable () throws -> Void = {
            try requireRuntimeSwitchTargetCredit(transaction.intent, since: adapter.begun)
            try adapter.check()
            try requireRuntimeSwitchLiveTarget(target)
        }
        // The package goes in as the target's first prompt: a TUI without input creates no session.
        let openCodePrompt = try await openCodeRuntimeSwitchPrompt(target, resumes: resumes, handoff: handoff)
        let initialPrompt = openCodePrompt ?? (target.isAntigravitySession && !resumes ? handoff.startPrompt : nil)
        try await launchRuntimeSwitchTarget(
            target, resumes: resumes, replacement: adapter.transition?.replacement,
            adapter: adapter, openCodePrompt: initialPrompt, authorize: authorize,
        )
        try authorize()
        // The prompt carried the package, so the named session's first user message is the proof that
        // the target runs exactly this task (review A/B). Nothing is queued afterwards: no second input.
        if let openCodePrompt {
            guard await confirmSwitchedOpenCodeTarget(target, prompt: openCodePrompt) else {
                throw NativeControlError("Die neue OpenCode-Sitzung hat das Übergabepaket nicht als erste Eingabe.")
            }
        } else if !target.isAntigravitySession,
                  !Self.continuesSameConversation(source: adapter.source, target: transaction.intent.target) {
            try await enqueueRuntimeSwitchPackage(
                handoff, transaction: transaction, target: target, authorize: authorize,
            )
        }
    }

    private func prepareRuntimeSwitchTarget(
        _ transaction: RuntimeSwitchTransaction, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws -> (PersistedSessionReference, Bool) {
        let source = adapter.source, intent = transaction.intent, target = intent.target
        let existing = try await runtimeSwitchExistingThread(intent, source: source)
        var thread = existing.thread
        let history = existing.history
        let resumes = thread != nil
        if target.provider == .claude || target.provider == .antigravity {
            thread = thread ?? UUID().uuidString.lowercased()
        } else if target.provider != .openCode {
            thread = try await prepareRuntimeSwitchCodexThread(
                transaction, requested: thread, history: history, adapter: adapter,
            )
        }
        guard let reference = Self.runtimeSwitchTargetReference(
            source: source, target: target, thread: thread, history: history,
        ) else { throw NativeControlError("Dieser Anbieter kann nur einen belegten vorhandenen Thread fortsetzen.") }
        return (reference, resumes)
    }

    /// The exact target identity the coordinator checkpoints before any target process runs; nil without a
    /// thread to continue. An OpenCode account keeps its sessions in its own home: another account cannot
    /// continue the source's native session. A new conversation is named here in OpenCode's own form and
    /// launched with `--session` (it creates that session), with the handover package as its first input;
    /// before 9.11.2026 it was left unnamed, and every such switch rolled back as a contradictory binding
    /// (`validate`: no thread, TC#35).
    nonisolated static func runtimeSwitchTargetReference(
        source: WorkspaceSession, target: SessionRuntimeTarget, thread: String?, history: AccountID,
        newOpenCodeSession: () -> String = { OpenCodeSessionIdentifier.make() },
    ) -> PersistedSessionReference? {
        let thread = target.provider == .openCode ? thread ?? newOpenCodeSession() : thread
        guard let thread else { return nil }
        return .init(
            id: source.id, projectID: source.projectID, accountID: target.accountID, historyAccountID: history,
            threadID: thread, name: source.session, model: target.model,
            reasoning: target.reasoningEffort ?? source.reasoning, permissions: source.permissions,
            memory: source.memory, computerUsePolicy: source.computerUsePolicy, workingDirectory: source.path,
            updatedAt: Date(), handoffOrigin: source.handoffOrigin,
        )
    }

    /// The native thread the target continues (same thread, or the segment it ran on before) and its
    /// history account; no thread means the target starts a new conversation.
    func runtimeSwitchExistingThread(
        _ intent: RuntimeSwitchIntent, source: WorkspaceSession,
    ) async throws -> (thread: String?, history: AccountID) {
        let target = intent.target
        let journal = try await RuntimeSessionJournalStore.shared.snapshot(for: source.id)
        let previous = journal.segments.last {
            $0.target.provider == target.provider && $0.target.accountID == target.accountID && $0
                .workingDirectory == source.path
        }
        let sameNativeProvider = intent.sourceTarget.provider == target.provider
        let nativeCodexTransfer = intent.sourceTarget.provider == .codex && target.provider == .codex
        let thread = sameNativeProvider && (source.accountID == target.accountID || nativeCodexTransfer)
            ? source.threadID : previous?.threadID
        let history = nativeCodexTransfer ? source.effectiveHistoryAccountID
            : (previous?.historyAccountID ?? target.accountID)
        return (thread, history)
    }

    private func prepareRuntimeSwitchCodexThread(
        _ transaction: RuntimeSwitchTransaction, requested: String?, history: AccountID,
        adapter: CockpitRuntimeSwitchAdapter,
    ) async throws -> String {
        guard let commands = sessionCommands else { throw SessionCommandError.accountUnavailable }
        let intent = transaction.intent
        if let requested {
            _ = try await commands.validateHistoryBinding(
                accountID: intent.target.accountID, historyAccountID: history, threadID: requested,
            )
            await commands.bindThreadHistory(
                accountID: intent.target.accountID,
                threadID: requested,
                historyAccountID: history,
            )
            return requested
        }
        // Native preparation creates an idle thread and proves its short-lived writer ended.
        // The first executable turn is submitted only after checkpointing the returned identity.
        return try await commands.receiveExternalHandoff(
            accountID: intent.target.accountID, existingThreadID: nil, reactivateGoal: false,
            workingDirectory: URL(fileURLWithPath: adapter.source.path), model: intent.target.model,
            sourceThreadID: adapter.source.threadID, reasoningEffort: intent.target.reasoningEffort,
            sourceName: adapter.source.session, sourceAccountName: adapter.source.account,
            context: .init(visibleHistory: [], goal: nil, lastPlan: nil), permissions: adapter.source.permissions,
            authorize: { try await MainActor.run { try adapter.authorize(transaction) } },
        )
    }

    /// A target account billed per use that refused a turn for lack of credit cannot take the switch, and
    /// the switch says so. Its refusal may show only once the switch has bound the tile there and Claude
    /// tried, and the caller's own check then reads it as "no longer wanted": lead 2BFD4C58 rolled back
    /// twice onto an empty Claude API account with nothing but `SessionInputNotWanted` (3./4.11.2026).
    /// Checked before that check, so the rollback names the reason; the proof outlives the rollback. Only a
    /// refusal of this attempt counts: an older one already keeps automatic switches off the account before the
    /// source stops (`accountOutOfCredit`), and a switch the user chose after a top-up is the recheck itself.
    func requireRuntimeSwitchTargetCredit(_ intent: RuntimeSwitchIntent, since begun: Date) throws {
        let account = intent.target.accountID
        guard account != intent.sourceTarget.accountID,
              let refused = CockpitAccountCreditRefusals.refusedAt(account), refused >= begun,
              let refusal = accountCreditRefusal(account) else { return }
        throw SessionAccountTransferError(.targetRestore, refusal)
    }

    /// `reserve` false only for a rolled-back source: its own reserve must not leave the tile stopped (TC#123).
    func requireRuntimeSwitchLiveTarget(_ target: WorkspaceSession, reserve: Bool = true) throws {
        try CockpitScopeStopLatch.shared.requireAllowed(session: target.id, project: target.projectID)
        if reserve {
            try CockpitAccountWorkReserve.shared.requireWork(target.accountID)
        }
        guard !Task.isCancelled, let current = windowRegistry.hotSession(for: target.id),
              current.projectID == target.projectID, current.computerUsePolicy == target.computerUsePolicy,
              RuntimeSwitchSourceBinding(current) == RuntimeSwitchSourceBinding(target)
        else { throw RuntimeJournalError.bindingChanged }
    }
}

extension CockpitRootView {
    func launchRuntimeSwitchTarget(
        _ target: WorkspaceSession, resumes: Bool,
        replacement: WorkspaceSessionReplacementReceipt? = nil, adapter: CockpitRuntimeSwitchAdapter? = nil,
        continuesTurn: Bool = false, openCodePrompt: String? = nil,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        guard let runtime = runtimeStore.runtime(for: target.id) ?? runtimeStore.materialize(target),
              !runtime.lifecycle.isRunning else { throw SessionCommandUIError.runtimeUnavailable }
        try authorize()
        switch target.provider {
        case .claude:
            try await launchRuntimeSwitchClaude(
                target,
                runtime: runtime,
                resumes: resumes,
                replacement: replacement,
                adapter: adapter,
                authorize: authorize,
            )
        case .openCode:
            // The same role as a Claude or Codex target of this switch gets (`prepareOpenCodeRole`).
            try await prepareOpenCodeRole(
                target.id, account: target.accountID, directory: URL(fileURLWithPath: target.path), isWorker: false,
            )
            let configuration = try await OpenCodeSessionSupport.launchConfiguration(
                .interactive(
                    prompt: openCodePrompt ?? (continuesTurn ? Self.continueAfterRestartMessage : nil),
                    session: target.threadID,
                ),
                directory: URL(fileURLWithPath: target.path),
                model: target.model, tileID: target.id, environment: ClaudeSessionSupport.loginEnvironment(),
                writesServiceDigest: true, home: openCodeHomeOverride, account: target.accountID,
            )
            try await runtime.replaceDescriptor(
                target,
                configuration: configuration,
                authorizeLaunch: { try authorize() },
            )
        case .antigravity:
            try await launchRuntimeSwitchAntigravity(
                target, runtime: runtime, resumes: resumes, initialPrompt: openCodePrompt, authorize: authorize,
            )
        default:
            try await launchRuntimeSwitchCodex(target, runtime: runtime, replacement: replacement, authorize: authorize)
        }
        guard runtime.lifecycle.isRunning
        else { throw NativeControlError("Die native Zielruntime wurde nicht gestartet.") }
    }

    private func launchRuntimeSwitchClaude(
        _ target: WorkspaceSession, runtime: WorkspaceSessionRuntime, resumes: Bool,
        replacement: WorkspaceSessionReplacementReceipt?, adapter: CockpitRuntimeSwitchAdapter?,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        guard let conversation = target.threadID.flatMap(UUID.init(uuidString:))
        else { throw RuntimeJournalError.bindingChanged }
        let configuration = try await withRuntimeSwitchAPIStart(target, adapter: adapter, isNew: !resumes) {
            try await restoredClaudeConfiguration(target, sessionID: conversation, canResume: resumes)
        }
        try await runtime.replaceDescriptor(
            target,
            configuration: configuration,
            replacementReceipt: replacement,
            authorizeLaunch: { try authorize() },
        )
        try authorize()
        await resumeClaudeSupervision(target)
    }

    private func launchRuntimeSwitchAntigravity(
        _ target: WorkspaceSession, runtime: WorkspaceSessionRuntime, resumes: Bool,
        initialPrompt: String?, authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        let effort = target.reasoning == "Standard" ? nil : target.reasoning
        let configuration = try await AntigravitySessionSupport.configuration(
            accountID: target.accountID, directory: URL(fileURLWithPath: target.path), model: target.model,
            effort: effort, conversationID: resumes ? target.threadID : nil, permissions: target.permissions,
            initialPrompt: initialPrompt, tileID: target.id,
        )
        try await runtime.replaceDescriptor(target, configuration: configuration, authorizeLaunch: { try authorize() })
    }

    private func launchRuntimeSwitchCodex(
        _ target: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        replacement: WorkspaceSessionReplacementReceipt?, authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        guard let commands = sessionCommands else { throw SessionCommandError.accountUnavailable }
        guard let reference = target.persistedReference else {
            throw NativeControlError("Das Wechselziel hat keine native Sitzungsreferenz; die Quelle kehrt zurück.")
        }
        let managed = try await managedRestoreLaunch(
            for: target,
            reviewedPermissions: target.permissions,
            authorize: authorize,
        )
        let launch = if let managed {
            managed
        } else {
            try await commands.restore(
                reference,
                workingDirectory: URL(fileURLWithPath: target.path),
                permissions: target.permissions,
            )
        }
        try authorize()
        try await runtime.replaceDescriptor(
            target,
            configuration: launch.plan.configuration,
            replacementReceipt: replacement,
            authorizeLaunch: { try authorize() },
        )
        try authorize()
        await persistAndSuperviseRestoredSession(target)
    }
}
