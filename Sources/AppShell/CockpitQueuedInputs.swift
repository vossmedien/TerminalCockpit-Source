import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

struct DormantProjectLeadInstructionPreparation {
    let hasNativeIntent: Bool
    let waiting: Bool
    let validBinding: Bool
    let matchingTarget: Bool
    let stopped: Bool
    let manuallyPaused: Bool
    let accountBlocked: Bool
    let alreadyRunning: Bool
    let restorationPending: Bool
}

extension CockpitRootView {
    /// Types the next queued input once the session is ready for it (`takesQueuedInput`), also out of view.
    /// Under the launch hold only the user's own message reaches its own tile (`explicitTarget`) and the brief
    /// of a worker the user's board "Starten" click started in this run; nothing else moves or counts.
    func deliverQueuedInputs(explicitTarget: SessionID? = nil) {
        guard !recoveryDecisionGate.holdsAutomaticWork else {
            if let explicitTarget {
                deliverQueuedInputIfReady(for: explicitTarget, onlyUserInput: true)
            }
            for worker in CockpitUserStartedDelegations.workerSessions() where worker != explicitTarget {
                deliverQueuedInputIfReady(for: worker)
            }
            return
        }
        expireWaitingInputs()
        reconcileNativeInstructions()
        deliverPendingProjectLeadMessages()
        reconcileWorkPackageResults()
        recoverLegacyNativeInputs()
        recoverClaudeMigrationContinuations()
        transferHandedOffWorkerReports()
        resumeGoalWaitsForWorkerReports()
        releaseHeldBlockedGoalPickers()
        escalateOverdueLeadInputs()
        watchHostLoad()
        for session in CockpitWorkerLinks.shared.releaseUnboundInputs() {
            CockpitOrchestrationLog.logger.notice(
                "input of \(session.rawValue, privacy: .public) counted as delivered: no thread after 5 min",
            )
        }
        for session in CockpitWorkerLinks.shared.inputs.keys {
            deliverQueuedInputIfReady(for: session)
        }
    }

    private func deliverableQueue(
        for session: SessionID, tile: WorkspaceSession?, onlyUserInput: Bool,
    ) -> [CockpitQueuedInput] {
        (CockpitWorkerLinks.shared.queuedInputs[session] ?? []).filter {
            (!onlyUserInput || $0.sender == .user)
                && !isStaleWorkerReport($0, session: tile) && runtimeSwitchPermitsQueuedInput($0, session: session)
        }
    }

    /// `onlyUserInput`: under the launch hold the user's own message passes, a queued peer or
    /// schedule input for the same tile does not ride along.
    private func deliverQueuedInputIfReady(for session: SessionID, onlyUserInput: Bool = false) {
        let links = CockpitWorkerLinks.shared
        let journal = NativeInstructionJournal.shared
        let tile = windowRegistry.hotSession(for: session)
        let codex = tile.map(\.providerDescriptor.supportsCodexGoalProtocol) ?? false
        let queue = deliverableQueue(for: session, tile: tile, onlyUserInput: onlyUserInput)
        guard !links.deliveringInputs.contains(session), links.awaitingThread[session] == nil else { return }
        let userChannel = queue.contains { $0.sender == .user } && (tile.map(userChannelOpen) ?? false)
        guard let entry = Self.nextInput(
            queue, codex: codex, records: journal.records,
            nativePeerSession: Self.nativePeerPrioritySession(
                tile, context: orchestration?.currentContext(forSession: session),
                isProjectLead: isProjectLeadTile(session),
            ),
            channelOpen: tile.map(nativeChannelOpen) ?? false, userChannelOpen: userChannel,
            declined: NativeChannelDeclines.current(),
        )
        else { return }
        guard !wakesBeforeDelivery(session, queue: queue) else { return }
        let record = entry.nativeIntentID.flatMap { journal.records[$0] }
        let firstDirectAttempt = Self.bypassesInputThrottle(
            entry, record: record, userChannelOpen: userChannel, attemptedIntentIDs: &links.directInputInitialAttempts,
        )
        guard firstDirectAttempt || Date().timeIntervalSince(links.lastInputAt[session] ?? .distantPast) > 15
        else { return }
        let lifecycle = runtimeStore.runtime(for: session)?.lifecycle
        guard lifecycle?.isRunning == true || entry.nativeIntentID != nil else { return }
        links.deliveringInputs.insert(session)
        NativeChannelDeclines.tries(entry, queue: queue, session: session)
        Task {
            defer {
                links.deliveringInputs.remove(session)
                if firstDirectAttempt {
                    links.lastInputAt[session] = Date()
                }
            }
            guard let tile else { return }
            await deliverQueuedInput(entry, session: tile, lifecycle: lifecycle)
        }
    }

    /// A sleeping target wakes first and its unchanged entry is typed on a later pass. While that
    /// resume runs, no dormant-lead reattachment may race it. A sleeping lead gathers reports, notes
    /// and notices into one wake; the user's or orchestrator's own message and a worker's report
    /// wake it at once (a report waited for the lead's acceptance, 24.10.2026).
    private func wakesBeforeDelivery(_ session: SessionID, queue: [CockpitQueuedInput]) -> Bool {
        guard runtimeStore.runtime(for: session)?.lifecycle.isRunning != true else {
            CockpitLeadWakeBatch.close(session)
            return false
        }
        let urgent = queue.contains(where: Self.wakesLeadAtOnce)
        return holdsLeadWake(session, urgent: urgent) || wakeSleepingSession(session, trigger: .delivery)
            || CockpitResourceComposition.shared.isResuming(session)
    }

    /// Ordering only; the existing native transport still renews all authorizations before sending.
    static func nativePeerPrioritySession(
        _ session: WorkspaceSession?, context: OrchestrationSessionContext?, isProjectLead: Bool,
    ) -> SessionID? {
        guard let session, session.providerDescriptor.supportsCodexGoalProtocol else { return nil }
        // Leads retain their existing reattachment path; workers need an already bound backend.
        if isProjectLead {
            return session.id
        }
        guard let context, !context.usesTerminalInput, let thread = session.threadID, !thread.isEmpty,
              context.identity.sessionID == session.id, context.identity.projectID == session.projectID,
              context.identity.accountID == session.accountID, context.identity.threadID == thread,
              context.workingDirectory == URL(fileURLWithPath: session.path)
        else { return nil }
        return session.id
    }

    private func deliverQueuedInput(
        _ entry: CockpitQueuedInput, session: WorkspaceSession, lifecycle: TerminalLifecycleController?,
    ) async {
        guard let lifecycle, lifecycle.isRunning else {
            if await shouldPrepareDormantProjectLeadInstruction(entry, session: session) {
                await prepareDormantProjectLeadInstruction(entry)
            }
            return
        }
        if entry.legacyDeliveryUncertain {
            await recoverLegacyNativeInput(entry, session: session)
        } else if entry.nativeIntentID != nil {
            await deliverNativeInstruction(entry, to: session)
        } else if session.isOpenCodeSession {
            await routeQueuedInputToOpenCode(entry, to: session)
        } else {
            await routeQueuedInput(entry, to: session, lifecycle: lifecycle)
        }
    }

    private func shouldPrepareDormantProjectLeadInstruction(
        _ entry: CockpitQueuedInput, session: WorkspaceSession,
    ) async -> Bool {
        guard let intentID = entry.nativeIntentID,
              let record = try? await NativeInstructionJournal.shared.lookup(intentID),
              let binding = record.receipt.projectLead else { return false }
        return Self.permitsDormantProjectLeadInstructionPreparation(.init(
            hasNativeIntent: true,
            waiting: record.receipt.phase == .waiting,
            validBinding: validProjectLeadInstruction(record.receipt),
            matchingTarget: Self.matchesNativeSession(record.receipt, actual: session)
                && binding.owns(record.receipt.target),
            stopped: scopeStopped(session),
            manuallyPaused: CockpitManualGoalPauses.holds(session),
            accountBlocked: accountHold(session.accountID) != nil,
            alreadyRunning: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
            restorationPending: Self.leadAwaitsRestoration(session),
        ))
    }

    private func prepareDormantProjectLeadInstruction(_ entry: CockpitQueuedInput) async {
        guard let intentID = entry.nativeIntentID,
              let record = try? await NativeInstructionJournal.shared.lookup(intentID) else { return }
        _ = try? await prepareProjectLeadInstruction(record)
    }

    static func permitsDormantProjectLeadInstructionPreparation(
        _ preparation: DormantProjectLeadInstructionPreparation,
    ) -> Bool {
        preparation.hasNativeIntent && preparation.waiting && preparation.validBinding && preparation.matchingTarget
            && !preparation.stopped && !preparation.manuallyPaused
            && !preparation.accountBlocked && !preparation.alreadyRunning && preparation.restorationPending
    }

    /// A text of the orchestrator or the Cockpit goes to a Claude tile over its own socket, busy or not, and
    /// to an OpenCode tile over its API; typed, it waits for a ready input and carries a header saying so.
    private func routeQueuedInput(
        _ entry: CockpitQueuedInput, to workspaceSession: WorkspaceSession, lifecycle: TerminalLifecycleController,
    ) async {
        let session = workspaceSession.id
        var codexFallbackReason: String?
        if entry.sender != .user, workspaceSession.isClaudeSession {
            if await relayClaudeQueuedInput(entry, to: workspaceSession) {
                return
            }
        } else if workspaceSession.providerDescriptor.supportsCodexGoalProtocol {
            if await deliverCodexQueuedInputOverAppServer(
                entry, to: workspaceSession, fallbackReason: &codexFallbackReason,
            ) {
                return
            }
        }
        guard await takesQueuedInput(workspaceSession, lifecycle: lifecycle) else { return }
        do {
            let typed = CockpitPlanStart.typedInput(
                entry.sender.typed(entry.text, claude: workspaceSession.isClaudeSession),
                plan: CockpitPlanStart.pendingCodexPlans.contains(session) ? .user : nil,
                claude: workspaceSession.isClaudeSession, hasThread: workspaceSession.threadID != nil,
            )
            try await deliverQueuedInput(typed, id: entry.id, sessionID: session, workspaceSession: workspaceSession)
            CockpitPlanStart.pendingCodexPlans.remove(session)
            if entry.sender == .user {
                CockpitInstructionReceipts.noteTyped(entry.text, in: session)
            }
            if Self.waitsForThread(windowRegistry.hotSession(for: session)) {
                CockpitWorkerLinks.shared.holdUntilThread(session)
            } else {
                CockpitWorkerLinks.shared.acknowledgeInput(entry, for: session)
            }
            if entry.sender == .orchestrator {
                await noteTypedRelay(to: workspaceSession, fallbackReason: codexFallbackReason)
            }
        } catch {
            CockpitWorkerLinks.shared.lastInputAt[session] = Date()
        }
    }

    private func relayClaudeQueuedInput(_ entry: CockpitQueuedInput, to session: WorkspaceSession) async -> Bool {
        let outcome = await relayOverOwnChannel(entry.text, sender: entry.sender, to: session)
        switch outcome {
        case .notYet:
            CockpitWorkerLinks.shared.lastInputAt[session.id] = Date()
            return true
        case .unavailable:
            return false
        case .delivered, .held, .unconfirmed:
            CockpitWorkerLinks.shared.acknowledgeInput(entry, for: session.id)
            await noteRelay(outcome, sender: entry.sender, session: session)
            return true
        }
    }

    /// F-A: queued into OpenCode's own inbox, never typed. Not admitted, the entry stays first in the queue.
    func routeQueuedInputToOpenCode(_ entry: CockpitQueuedInput, to session: WorkspaceSession) async {
        let key = "queued-input:" + entry.id.uuidString
        guard await admitIntoOpenCode(entry.sender.typed(entry.text, claude: false), key: key, to: session) else {
            CockpitWorkerLinks.shared.lastInputAt[session.id] = Date()
            return
        }
        if entry.sender == .user {
            CockpitInstructionReceipts.noteTyped(entry.text, in: session.id)
        }
        CockpitWorkerLinks.shared.acknowledgeInput(entry, for: session.id)
    }

    /// A Codex tile is saved only with its thread, which its first input creates.
    static func waitsForThread(_ session: WorkspaceSession?) -> Bool {
        guard let session else { return false }
        return session.providerDescriptor.supportsCodexGoalProtocol && session.threadID == nil
    }

    private func deliverQueuedInput(
        _ text: String, id: UUID, sessionID: SessionID, workspaceSession: WorkspaceSession?,
    ) async throws {
        let instructionID = "queued-input:" + id.uuidString
        if let workspaceSession, let receipt = ClaudeMigrationReceipts.receipt(for: text, session: workspaceSession) {
            guard let commands = sessionCommands else { throw SessionCommandError.accountUnavailable }
            try await Self.typeIntoClaude(
                text, sessionID: sessionID, store: runtimeStore,
                submissionConfirmed: {
                    try await commands.hasExactUserTurn(
                        accountID: receipt.targetAccountID, threadID: receipt.targetThreadID, text: text,
                    )
                },
                conditions: .init(instructionID: instructionID),
            )
            ClaudeMigrationReceipts.acknowledgeContinuation(text, for: workspaceSession)
            await orchestration?.noteInChat(
                "\(workspaceSession.project): Codex hat den Fortsetzungsauftrag angenommen. "
                    + "Die Bestätigung der gelesenen Kontextübernahme folgt in der Session.",
                visible: true,
            )
        } else {
            // Out of view the mirror cannot show the input gone; the transcript can.
            // Readiness again with the tile's lock held and before every Return.
            let hidden = runtimeStore.runtime(for: sessionID)?.lifecycle.showsLiveScreen == false
            let receipt = hidden ? workspaceSession.flatMap { transcriptReceipt(for: text, in: $0) } : nil
            try await Self.typeIntoClaude(
                text, sessionID: sessionID, store: runtimeStore, submissionConfirmed: receipt,
                conditions: .init(instructionID: instructionID, check: typingCheck(sessionID)),
            )
        }
    }
}
