import AutomationDomain
import ClaudeCLIAdapter
import CoreDomain
import Foundation
import SessionFeature

@MainActor
private final class NativeInstructionAttempt {
    let id = UUID()
    let initialReceipt: NativeInstructionReceipt
    let lifecycle: TerminalLifecycleController
    let processIdentifier: Int32?
    let permissions: SessionPermissionConfiguration
    let userInputGeneration: UInt64?
    let sessionBinding: SessionGoalBinding
    let historyAccountID: AccountID
    var began = false
    var sendingReceipt: NativeInstructionReceipt?
    var pasteProof: NativeInstructionOwnPasteProof?
    /// Set right before this attempt's first paste or Return (`willSendBytes`); until then no byte left.
    var mayHaveSent = false
    /// What this attempt types, including a plan command; its own paste is checked against this.
    var typedText: String?
    var lastWaitReason: String?

    init(receipt: NativeInstructionReceipt, lifecycle: TerminalLifecycleController, session: WorkspaceSession) {
        initialReceipt = receipt
        self.lifecycle = lifecycle
        processIdentifier = lifecycle.processIdentifier
        permissions = session.permissions
        userInputGeneration = lifecycle.userInputGeneration
        sessionBinding = SessionGoalBinding(session)
        historyAccountID = session.effectiveHistoryAccountID
    }

    func matches(_ receipt: NativeInstructionReceipt) -> Bool {
        began ? receipt.phase == .sending && receipt == sendingReceipt
            : receipt.phase == .waiting && receipt == initialReceipt
    }
}

extension CockpitRootView {
    static var openCodeAdmissionOverride: (@MainActor (String, String, WorkspaceSession) async -> Bool)? // test seam

    func deliverNativeInstruction(_ entry: CockpitQueuedInput, to session: WorkspaceSession) async {
        guard let intentID = entry.nativeIntentID else { return }
        let journal = NativeInstructionJournal.shared
        do {
            guard let initial = try await journal.lookup(intentID), initial.text == entry.text else {
                return NativeInputHolds.note(session.id, "journal record missing or text differs")
            }
            let record = try await prepareProjectLeadInstruction(initial)
            guard record.receipt.phase == .waiting else {
                if record.receipt.phase == .sending {
                    try await journal.transition(intentID, to: .unknown, detail: "Früherer Versand ist ungeklärt.")
                }
                CockpitWorkerLinks.shared.acknowledgeInput(entry, for: session.id)
                return
            }
            let target = await currentUnsentPeerTarget(record)
            if try await !journal.rejectObsoleteUnsentPeer(record, currentTarget: target) {
                try await deliverNativeInstructionTransport(record, session: session)
            }
            if journal.records[intentID]?.receipt.phase == .sending {
                try await journal.transition(intentID, to: .submitted, detail: Self.typedSubmissionDetail(intentID))
            }
        } catch {
            CockpitNativeDeliveryDiagnostic.record(.deliveryCatch, error: error, receiptID: entry.id)
            if await (try? journal.lookup(intentID))?.receipt.phase == .sending {
                _ = try? await journal.transition(
                    intentID, to: .unknown, detail: "Eingabeausgang ungeklärt; kein erneuter Versand.",
                )
            } else {
                await recordNativePeerWait(intentID, session: session.id, error: error)
            }
        }
        if journal.records[intentID]?.receipt.phase != .waiting {
            CockpitWorkerLinks.shared.acknowledgeInput(entry, for: session.id)
        }
        CockpitWorkerLinks.shared.lastInputAt[session.id] = Date()
    }

    func typeNativeInstruction(
        _ record: NativeInstructionRecord, session: WorkspaceSession, lifecycle: TerminalLifecycleController,
    ) async throws {
        let intentID = record.receipt.intentID
        let attempt = NativeInstructionAttempt(receipt: record.receipt, lifecycle: lifecycle, session: session)
        let typed = CockpitPlanStart.typedInput(
            record.text, plan: record.receipt.launchPlan?.planApproval, claude: session.isClaudeSession,
            hasThread: session.threadID != nil,
        )
        attempt.typedText = typed
        do {
            try await typeInstruction(typed, session: session, attempt: attempt)
        } catch {
            // A brief marked `sending` that stopped before its paste (execution stopped, tile not
            // ready) stayed `unknown` for good and never arrived (build 1614, fca97bb3).
            if attempt.began, !attempt.mayHaveSent, session.isClaudeSession,
               let current = NativeInstructionJournal.shared.records[intentID]?.receipt, attempt.matches(current) {
                _ = try? await NativeInstructionJournal.shared.returnUnsent(
                    intentID, expected: current, redelivery: false,
                    detail: "Vor dem Einfügen angehalten; wartet auf den nächsten Versuch.",
                )
            }
            throw error
        }
    }

    private func typeInstruction(
        _ typed: String, session: WorkspaceSession, attempt: NativeInstructionAttempt,
    ) async throws {
        let intentID = attempt.initialReceipt.intentID
        guard !session.isOpenCodeSession else {
            return try await admitInstruction(typed, session: session, attempt: attempt)
        }
        try await typeAnswer(typed, into: session.id, conditions: .init(
            instructionID: "native:\(intentID)",
            check: { try await requireNativeInstructionReadiness(intentID, attempt: attempt) },
            finalCheck: { try await requireInstructionAuthority(intentID, attempt: attempt) },
            beforeInput: { try await beginNativeInstruction(intentID, attempt: attempt) },
            submissionConfirmed: { await nativeInstructionSubmitted(typed, session: session, attempt.initialReceipt) },
            requiresSubmissionProof: Self.requiresSubmissionProof(session, attempt.initialReceipt),
            afterSuccessfulPaste: { pastedLifecycle in
                try recordNativeInstructionPaste(intentID, attempt: attempt, lifecycle: pastedLifecycle)
            },
            willSendBytes: { attempt.mayHaveSent = true },
        ))
    }

    /// F-A: never typed; queued under the key "native:<intent>" (retries admit once); waits until admitted.
    private func admitInstruction(
        _ text: String, session: WorkspaceSession, attempt: NativeInstructionAttempt,
    ) async throws {
        let intentID = attempt.initialReceipt.intentID
        try await requireNativeInstructionReadiness(intentID, attempt: attempt)
        try await requireInstructionAuthority(intentID, attempt: attempt)
        let admit = Self.openCodeAdmissionOverride ?? { await admitIntoOpenCode($0, key: $1, to: $2) }
        guard await admit(text, "native:" + intentID, session) else { throw SessionInputNotReady() }
        try await beginNativeInstruction(intentID, attempt: attempt)
    }

    private func requireInstructionAuthority(_ intentID: String, attempt: NativeInstructionAttempt) async throws {
        guard let current = NativeInstructionJournal.shared.records[intentID]?.receipt,
              attempt.matches(current) else { throw SessionInputNotWanted() }
        try await requireBoundCompanionInstructionExecution(current)
        try CockpitAutonomousWorkerAuthority.require(current)
        try requireProjectLeadInstructionExecution(current)
        try requireScheduledOrchestratorInstructionExecution(current)
        try requireWorkerReportExecution(current)
        if current.authorizationScope == "external-note" {
            guard let target = windowRegistry.hotSession(for: current.target.sessionID),
                  attempt.sessionBinding.matches(target), target.effectiveHistoryAccountID == attempt.historyAccountID
            else { throw SessionInputNotWanted() }
            try requireExternalNoteAllowed(target)
        }
    }

    private func beginNativeInstruction(_ intentID: String, attempt: NativeInstructionAttempt) async throws {
        try await requireNativeInstructionReadiness(intentID, attempt: attempt)
        if !attempt.began {
            guard let receipt = NativeInstructionJournal.shared.records[intentID]?.receipt,
                  receipt.phase == .waiting else { throw SessionInputNotWanted() }
            let tile = windowRegistry.hotSession(for: receipt.target.sessionID)
            let threadID = receipt.target.threadID ?? receipt.observedThreadID ?? tile?.threadID
            var baseline: [String]?
            if receipt.target.engineIdentifier == "codex", let thread = threadID,
               tile?.providerDescriptor.supportsCodexGoalProtocol != false {
                guard let commands = sessionCommands else { throw SessionInputNotReady() }
                baseline = try await commands.nativeTurnIDs(accountID: receipt.target.accountID, threadID: thread)
            }
            try await requireNativeInstructionReadiness(intentID, attempt: attempt)
            attempt.sendingReceipt = try await NativeInstructionJournal.shared.transition(
                intentID, to: .sending, observedThreadID: threadID, baselineTurnIDs: baseline,
            )
            attempt.began = true
        }
        // Renew target and authority after awaits before every byte; unknown never starts another attempt.
        try await requireNativeInstructionReadiness(intentID, attempt: attempt)
    }

    private func recordNativeInstructionPaste(
        _ intentID: String, attempt: NativeInstructionAttempt, lifecycle: TerminalLifecycleController,
    ) throws {
        guard attempt.pasteProof == nil, attempt.lifecycle === lifecycle,
              let record = NativeInstructionJournal.shared.records[intentID], attempt.matches(record.receipt),
              let current = windowRegistry.hotSession(for: record.receipt.target.sessionID),
              runtimeStore.runtime(for: current.id)?.lifecycle === lifecycle, lifecycle.isRunning,
              Self.matchesNativeSession(record.receipt, actual: current), current.permissions == attempt.permissions,
              let generation = attempt.userInputGeneration, lifecycle.userInputGeneration == generation,
              let pid = lifecycle.processIdentifier, pid == attempt.processIdentifier,
              let proof = NativeInstructionOwnPasteProof(
                  attemptID: attempt.id, receipt: record.receipt, processIdentifier: pid,
                  permissions: current.permissions, userInputGeneration: generation,
              ) else { throw SessionInputNotWanted() }
        attempt.pasteProof = proof
    }

    private func requireNativeInstructionReadiness(
        _ intentID: String,
        attempt: NativeInstructionAttempt,
    ) async throws {
        guard let receipt = NativeInstructionJournal.shared.records[intentID]?.receipt else {
            throw SessionInputNotReady()
        }
        switch await nativeInstructionReadiness(receipt, attempt: attempt) {
        case .ready: return
        case let .wait(reason):
            if attempt.lastWaitReason != reason, CockpitReportDeliveryOutcome.logsWait(reason, receipt.receiptID) {
                attempt.lastWaitReason = reason
                let sessionID = attempt.initialReceipt.target.sessionID.rawValue.uuidString
                CockpitOrchestrationLog.logger.notice(
                    "native input waits session=\(sessionID, privacy: .public): \(reason, privacy: .public)",
                )
            }
            throw SessionInputNotReady()
        case let .reject(reason):
            if receipt.phase == .waiting {
                try await NativeInstructionJournal.shared.transition(intentID, to: .rejected, detail: reason)
            }
            throw SessionInputNotWanted()
        }
    }

    private func nativeInstructionReadiness(
        _ receipt: NativeInstructionReceipt, attempt: NativeInstructionAttempt,
    ) async -> NativeInstructionReadiness {
        guard let generation = attempt.userInputGeneration else {
            return .wait("Manuelle Eingabeänderungen sind für diese Session noch nicht belegbar.")
        }
        guard attempt.matches(receipt),
              let session = windowRegistry.hotSession(for: receipt.target.sessionID),
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning,
              let pid = lifecycle.processIdentifier else { return .wait("Die native Session ist nicht verbunden.") }
        if receipt.authorizationID != nil {
            guard let scope = receipt.authorizationScope,
                  let check = NativeInstructionJournal.shared.authorizations[scope] else {
                return .wait("Die aktuelle Versandberechtigung wird noch verbunden.")
            }
            let readiness = await check(receipt)
            guard case .ready = readiness else { return readiness }
        }
        let isAPI = ClaudeAccountsController.shared.isAPI(session.accountID)
        if !isAPI, !lifecycle.showsLiveScreen, session.isClaudeSession, await !claudeIsIdleOutOfView(session.id) {
            return .wait("Die native Session ist noch beschäftigt.")
        }
        let apiInput = isAPI ? await claudeAPIConsoleInput(session.id) : nil
        let target = await nativeInstructionTarget(session)
        guard Self.matchesNativeTarget(receipt, actual: target) else {
            return Self.changedTargetReadiness(receipt, session: session, actual: target, began: attempt.began)
        }
        guard lifecycle.userInputGeneration == generation else {
            return attempt.began ? .reject("Manuelle Eingabe hat den begonnenen Versand unterbrochen.")
                : .wait("Manuelle Eingabe wartet vor dem Versand.")
        }
        guard let current = windowRegistry.hotSession(for: session.id),
              Self.matchesNativeSession(receipt, actual: current), lifecycle.isRunning,
              attempt.lifecycle === lifecycle, current.permissions == attempt.permissions,
              pid == attempt.processIdentifier,
              NativeInstructionJournal.shared.records[receipt.intentID]?.receipt == receipt,
              attempt.matches(receipt), runtimeStore.runtime(for: current.id)?.lifecycle === lifecycle,
              lifecycle.processIdentifier == pid else { return .reject("Die Zielsession wurde inzwischen ersetzt.") }
        return nativeComposerReadiness(receipt, attempt: attempt, session: current, runtime: target, apiInput: apiInput)
    }

    private func nativeComposerReadiness(
        _ receipt: NativeInstructionReceipt, attempt: NativeInstructionAttempt,
        session: WorkspaceSession, runtime: NativeInstructionTarget, apiInput: ClaudeAPIInputReceipt?,
    ) -> NativeInstructionReadiness {
        guard !session.isOpenCodeSession else { return .ready } // F-A: its inbox, never its screen
        let lifecycle = attempt.lifecycle
        let screen = lifecycle.liveInputScreenText, journal = NativeInstructionJournal.shared
        let isAPI = ClaudeAccountsController.shared.isAPI(session.accountID)
        let ownsPaste = journal.records[receipt.intentID].map { record in
            let text = attempt.typedText ?? record.text
            let draft = isAPI ? (CockpitClaudeAPIInput.ownsDraft(text, sessionID: session.id, store: runtimeStore)
                ? text : nil) : ClaudeInputBox.draft(in: screen)
            return attempt.pasteProof?.ownsDraft(
                draft, text: text, observation: .init(
                    attemptID: attempt.id, receipt: record.receipt, processIdentifier: lifecycle.processIdentifier,
                    runtimeRevision: runtime.runtimeRevision, permissions: session.permissions,
                    userInputGeneration: lifecycle.userInputGeneration,
                    cachedText: ClaudeUnsentMessages.pending[session.id],
                    cachedProcessIdentifier: ClaudeUnsentMessages.processes[session.id],
                ),
            ) == true
        } ?? false
        let dialog = ClaudeDialogGuard.isOpen(session.id, screen: lifecycle.liveScreenText)
        let typing = ClaudeUserInput.typedRecently(lifecycle.lastUserKeystroke)
        let draft = isAPI ? apiInput?.draftDigest != nil : ClaudeInputBox.draft(in: screen) != nil
        let screenReady = WorkerInputReadiness.isReady(lifecycle.liveScreenText)
        let ready = isAPI ? ClaudeIdleEvidence.apiIsIdle(apiInput, ownsDraft: ownsPaste)
            : (session.isClaudeSession && !lifecycle.showsLiveScreen) || screenReady
        guard !dialog, !typing, !draft || ownsPaste, ready else {
            // Only guard states, never draft text, key values or question bodies.
            return .wait("Composer: dialog=\(dialog) typing=\(typing) draft=\(draft) own=\(ownsPaste) ready=\(ready)")
        }
        return .ready
    }
}
