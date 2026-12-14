import AccountRuntimeAdapter
import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature

extension CockpitRootView {
    func runtimeSwitchPermitsQueuedInput(_ input: CockpitQueuedInput, session: SessionID) -> Bool {
        !CockpitRuntimeSwitchTransactions.held.contains(session)
            || input.nativeIntentID
            .flatMap { NativeInstructionJournal.shared.records[$0]?.receipt.authorizationScope } == "runtime-switch"
    }

    func enqueueRuntimeSwitchPackage(
        _ handoff: RuntimeHandoffFile, transaction: RuntimeSwitchTransaction, target: WorkspaceSession,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        let id = transaction.intent.inputID
        CockpitRuntimeSwitchTransactions.inputAuthorizations[id] = authorize
        configureRuntimeSwitchInputAuthorization()
        try await deliverRuntimeSwitchPackage(
            handoff, transaction: transaction, target: target, intentID: "runtime-switch:" + id,
        )
    }

    /// The prompt names the package only once the tile's own host holds it (TC#167).
    func deliverRuntimeSwitchPackage(
        _ handoff: RuntimeHandoffFile, transaction: RuntimeSwitchTransaction, target: WorkspaceSession,
        intentID: String,
    ) async throws {
        try await deliverRuntimeHandoffToHost(handoff, target: target)
        let receipt = await enqueueNativeInstruction(
            intentID: intentID, payloadIdentity: handoff.digest, text: handoff.startPrompt, into: target,
            authorizationID: transaction.intent.inputID, authorizationScope: "runtime-switch", sender: .cockpit,
        )
        guard ![.rejected, .unknown].contains(receipt.phase) else {
            throw NativeControlError(receipt.detail ?? "Übergabepaket wurde nicht sicher zur Zustellung aufgenommen.")
        }
    }

    /// A package whose switch no longer runs is never typed. It is settled as rejected instead of
    /// waiting: a waiting entry heads the tile's FIFO queue and would hold every later input back.
    /// Registered at bootstrap too, so packages left over from before a restart settle as well.
    /// Only the target's limit waits: it may still be the source's, read off the same tile (TC#292).
    /// The switch stays held meanwhile, and its rollback settles the package (`rejectUnsent…`).
    func configureRuntimeSwitchInputAuthorization() {
        configureNativeInstructionAuthorization(namespace: "runtime-switch") { receipt in
            guard let id = receipt.authorizationID,
                  let check = CockpitRuntimeSwitchTransactions.inputAuthorizations[id] else {
                return .reject("Die ursprüngliche Wechselausführung ist nicht aktiv; keine erneute Eingabe.")
            }
            do { try check(); return .ready }
            catch let error as NativeControlError where error.message == Self.handoverTargetLimited {
                return .wait(error.message)
            } catch { return .reject(error.localizedDescription) }
        }
    }

    /// Rollback settles its own unsent package at once; a typed or uncertain one stays as recorded.
    func rejectUnsentRuntimeSwitchPackage(_ transaction: RuntimeSwitchTransaction) async {
        let id = transaction.intent.inputID
        for intentID in ["runtime-switch:" + id, Self.runtimeSwitchRedeliveryIntent(id)]
            where NativeInstructionJournal.shared.records[intentID]?.receipt.phase == .waiting {
            _ = try? await NativeInstructionJournal.shared.transition(
                intentID, to: .rejected, detail: "Laufzeitwechsel zurückgenommen; Übergabepaket nicht gesendet.",
            )
        }
    }

    func confirmRuntimeSwitchAcceptance(
        _ transaction: RuntimeSwitchTransaction, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws -> Bool {
        if adapter.usesNativeModelMutation(transaction) {
            return try await confirmNativeRuntimeSwitchModel(transaction, adapter: adapter)
        }
        guard let reference = transaction.target else { throw RuntimeSwitchTransactionError.invalidState }
        // A new OpenCode conversation is named before its launch, so the reference carries its thread too.
        let target = runtimeSwitchSession(
            reference, template: adapter.source, provider: transaction.intent.target.provider,
        )
        try adapter.authorize(transaction)
        guard runtimeStore.runtime(for: target.id)?.lifecycle.isRunning == true else {
            throw NativeControlError("Die Zielruntime wurde vor der Kontextübernahme beendet.")
        }
        // The same native conversation with another model (free → Go): nothing was handed over, so the
        // unchanged thread and the running target are the proof, not a marker typed into it.
        if Self.continuesSameConversation(source: adapter.source, target: transaction.intent.target) {
            guard target.threadID == adapter.source.threadID else { return false }
            try adapter.authorize(transaction)
            return true
        }
        if !target.providerDescriptor.supportsNativeGoals {
            return try openCodeAcceptance(transaction, target: target, adapter: adapter)
        }
        let journal: RuntimeJournalSnapshot
        do { journal = try await captureRuntimeJournal(target) } catch {
            let known = try await RuntimeSessionJournalStore.shared.snapshot(for: target.id)
            guard Self.awaitsFirstTranscript(error, threadID: target.threadID, journal: known) else { throw error }
            // A tile that cannot read its package writes no first turn either (TC#167).
            try await redeliverMissingHostPackage(transaction, target: target, adapter: adapter)
            return false
        }
        let answered = journal.entries.contains {
            $0.segment.threadID == target.threadID && $0.segment.target.provider == transaction.intent.target.provider
                && $0.segment.historyAccountID == target.effectiveHistoryAccountID
                && $0.entry?.kind == .assistant
                && Self.confirmsAcceptance($0.entry?.text ?? "", nonce: transaction.intent.acceptanceNonce)
        }
        if !answered, await !claudeTargetRead(target, nonce: transaction.intent.acceptanceNonce) {
            try await redeliverMissingHostPackage(transaction, target: target, adapter: adapter)
            return false
        }
        try adapter.authorize(transaction)
        return try await confirmRuntimeSwitchGoal(transaction, target: target, adapter: adapter)
    }

    /// A Claude target often goes straight to work on the package without typing the marker (31.10.2026:
    /// three switches rolled back behind real commits). The nonce exists only in that file, so its
    /// tool result in the target's own transcript proves the read as surely as the marker does.
    private func claudeTargetRead(_ target: WorkspaceSession, nonce: UUID) async -> Bool {
        guard target.isClaudeSession, let conversation = target.threadID.flatMap(UUID.init(uuidString:)) else {
            return false
        }
        let file = ClaudeTranscriptStore.transcriptURL(
            sessionID: conversation, workingDirectory: URL(fileURLWithPath: target.path),
            configurationDirectory: ClaudeAccountsController.shared.configurationDirectory(for: target.accountID),
        )
        return await Task.detached(priority: .utility) {
            ClaudeTranscriptStore.tail(of: file, holdsAnyOf: [nonce.uuidString.lowercased(), nonce.uuidString])
        }.value
    }

    /// An OpenCode target has no native goal to read back: its prompt carried the task, and the start
    /// confirmed that the named session's first message is the package (`confirmSwitchedOpenCodeTarget`).
    /// Without a bound thread the tile would be invisible to journal, `cockpit_report` and the limit
    /// reader — that is no accepted switch (review C).
    private func openCodeAcceptance(
        _ transaction: RuntimeSwitchTransaction, target: WorkspaceSession,
        adapter: CockpitRuntimeSwitchAdapter,
    ) throws -> Bool {
        guard Self.openCodeSwitchAccepts(boundThread: target.threadID, packageDelivered: true) else {
            return false
        }
        try adapter.authorize(transaction)
        return true
    }

    /// The nonce exists only in the private package; its presence proves the file was read.
    /// Formatting tolerance covers a label, colon, case or wrapping quotes without weakening that proof.
    nonisolated static func confirmsAcceptance(_ text: String, nonce: UUID) -> Bool {
        text.lowercased().contains(nonce.uuidString.lowercased())
    }

    /// A new Claude conversation writes its transcript with its first turn; until then nothing is accepted.
    /// Once this thread was read, a missing transcript is a real failure and rolls back at once.
    nonisolated static func awaitsFirstTranscript(
        _ error: any Error, threadID: String?, journal: RuntimeJournalSnapshot,
    ) -> Bool {
        guard case ClaudeHandoffArchive.Error.missingTranscript = error else { return false }
        return !journal.segments.contains { $0.threadID == threadID }
    }

    /// A switch that carried no goal leaves no open work behind when the target's history holds none
    /// or only an ended one. 8.11.2026 (1861): a lead's earlier cleared goal rolled every limit switch back.
    nonisolated static func acceptsWithoutCarriedGoal(_ observedState: String?) -> Bool {
        observedState.map { ["complete", "cleared"].contains($0) } ?? true
    }

    /// A source goal that is not continued: an ended one hands over no open work, whatever an earlier
    /// switch left in a reused Claude thread, whose goal state is only read from its history (the goal
    /// itself is a hook of the running process); a native Codex goal or a paused one still needs the
    /// same state or none. 17.11.2026 (2a9f6c31, 1934): the reused thread still read its former goal as
    /// "usageLimited", and the demand for "cleared" rolled a working target back onto an account
    /// without credit.
    nonisolated static func acceptsEndedOriginalGoal(
        _ original: String, observed: String?, readFromHistory: Bool,
    ) -> Bool {
        observed == nil || readFromHistory && acceptsWithoutCarriedGoal(original)
    }

    private func confirmRuntimeSwitchGoal(
        _ transaction: RuntimeSwitchTransaction, target: WorkspaceSession, adapter: CockpitRuntimeSwitchAdapter,
    ) async throws -> Bool {
        let observed = try await runtimeHandoffGoal(target)
        guard let original = transaction.goal else { return Self.acceptsWithoutCarriedGoal(observed?.state) }
        let continues = ["active", "usageLimited"].contains(original.state)
        // The original held/terminal goal remains in its native source and package.
        guard continues || !Self.acceptsEndedOriginalGoal(
            original.state, observed: observed?.state, readFromHistory: target.isClaudeSession,
        ) else { return true }
        if let observed, observed.objective == original.objective,
           continues ? ["active", "usageLimited", "complete"].contains(observed.state) : observed.state == original
           .state {
            return true
        }
        guard continues, !adapter.goalTransferAttempted, !isGoalFreeRole(target.id),
              !CockpitManualGoalPauses.holds(target) else { return false }
        adapter.goalTransferAttempted = true
        if target.isClaudeSession {
            // A target at work offers no pause to type into; its goal stays stored and the driver sets it
            // during the turn. Rolling a working target back over that would cost more than it protects.
            let delivery = try await setSessionGoal(original.objective, in: target) {
                (try? adapter.authorize(transaction)) != nil
            }
            if case .heldByTile = delivery {
                return true
            }
        } else if target.providerDescriptor.supportsCodexGoalProtocol, let native = observed?.codexSnapshot,
                  native.objective == original.objective, native.state == .paused {
            let prior = try await RuntimeSwitchTransactionStore.shared.committedSourceGoal(
                sessionID: target.id, provider: transaction.intent.target.provider, threadID: target.threadID ?? "",
            )
            let sameThread = transaction.intent.source.threadID == target.threadID
                && transaction.intent.sourceTarget.provider == transaction.intent.target.provider
            guard (sameThread ? original : prior)?.codexSnapshot.map({
                $0.state == .active && $0.createdAt == native.createdAt && $0.objective == native.objective
                    && $0.tokenBudget == native.tokenBudget
            }) == true, let runtime = runtimeStore.runtime(for: target.id) else { return false }
            _ = try await resumeOriginalGoalOnce(
                target, runtime: runtime, expectedGoal: native,
                current: { (try? adapter.authorize(transaction)) != nil },
                authorizeEffect: { try await MainActor.run { try adapter.authorize(transaction) } },
            )
        }
        // A new Codex goal is created by the native agent from the package, never replaced here.
        return false
    }
}
