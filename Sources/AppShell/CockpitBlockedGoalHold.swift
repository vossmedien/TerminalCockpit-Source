import CodexAPI
import CoreDomain

/// A Goal its agent set to `blocked` waits for its owner. Automatic restart paths neither confirm
/// Codex's resume picker nor raise that picker as a card while no new input waits for the session.
/// The frontend itself still restores, so a later note or handback can reach it. Explicit user or lead resumes keep
/// their own path, and usage limits keep
/// the existing recovery (CaeliCrawler, 13.10.2026: every restart revived an empty status round).
enum BlockedGoalHold {
    static func holds(_ goal: CodexThreadGoalSnapshot?, hasNewInput: Bool) -> Bool {
        goal?.state == .blocked && !hasNewInput
    }

    @MainActor static func isNewInstruction(_ record: NativeInstructionRecord, for session: WorkspaceSession) -> Bool {
        record.receipt.phase == .waiting && CockpitRootView.matchesNativeSession(record.receipt, actual: session)
    }

    @MainActor static func isNewQueuedInput(
        _ entry: CockpitQueuedInput, for session: WorkspaceSession, records: [String: NativeInstructionRecord],
    ) -> Bool {
        guard !entry.legacyDeliveryUncertain else { return false }
        guard let intent = entry.nativeIntentID else { return true }
        guard let record = records[intent], record.receipt.receiptID == entry.id,
              record.text == entry.text, record.senderIdentifier == entry.sender.rawValue else { return false }
        return isNewInstruction(record, for: session)
    }
}

extension CockpitRootView {
    /// Input for this session that its agent has not seen yet: a queued or delivering message, a
    /// pending note, or a native instruction (worker report, handback, user message) not yet
    /// confirmed. Delivered input already ran a turn; an agent that blocked again after it waits.
    /// Input bound to an earlier account or thread of this tile does not count.
    func hasNewInputForBlockedGoal(_ session: WorkspaceSession) -> Bool {
        let sessionID = session.id
        let links = CockpitWorkerLinks.shared
        let records = NativeInstructionJournal.shared.records
        let queue = links.queuedInputs[sessionID] ?? []
        // Legacy import holds this same lock; uncertainty in its queue grants no wake authority.
        let deliveringNewInput = links.deliveringInputs.contains(sessionID) && queue.allSatisfy {
            BlockedGoalHold.isNewQueuedInput($0, for: session, records: records)
                && !isStaleWorkerReport($0, session: session)
        }
        return queue.contains {
            BlockedGoalHold.isNewQueuedInput($0, for: session, records: records)
                && !isStaleWorkerReport($0, session: session)
        }
            || deliveringNewInput || ClaudeUnsentMessages.pending[sessionID] != nil
            || CockpitSessionInsight.desk.pending.contains { $0.admitted.target.id == sessionID.rawValue.uuidString }
            || records.values.contains { BlockedGoalHold.isNewInstruction($0, for: session) }
    }

    /// Codex's resume picker of a held blocked Goal stays open in its tile, without a card. Until
    /// the first Goal read after launch the picker waits too, so a restart cannot raise its card.
    func holdsBlockedGoalPicker(_ session: WorkspaceSession) -> Bool {
        guard !session.isClaudeSession, let runtime = runtimeStore.runtime(for: session.id),
              GoalResumePrompt.isAwaitingResumeConfirmation(runtime.lifecycle.liveScreenText) else { return false }
        guard CockpitNativeGoalObservation.hasRead else { return true }
        let goal = CockpitNativeGoalObservation.latestGoals.last {
            $0.reference.sessionID == session.id && $0.reference.accountID == session.accountID
                && $0.reference.threadID == session.threadID
        }?.goal
        return BlockedGoalHold.holds(goal, hasNewInput: hasNewInputForBlockedGoal(session))
    }
}

@MainActor
enum BlockedGoalPickerRelease {
    static var inFlight = Set<SessionID>()
}

extension CockpitRootView {
    /// A held picker resumes its blocked Goal once new input waits for the tile: the restart pass
    /// that held it runs only once, and Codex delivery refuses a tile with an open selection.
    func releaseHeldBlockedGoalPickers() {
        guard let commands = sessionCommands, let permit = try? CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        else { return }
        for session in workspaceSessions where !session.isClaudeSession
            && CockpitWorkerLinks.shared.queuedInputs[session.id]?.isEmpty == false
            && !BlockedGoalPickerRelease.inFlight.contains(session.id) && !CockpitManualGoalPauses.holds(session) {
            guard let thread = session.threadID, let runtime = runtimeStore.runtime(for: session.id),
                  GoalResumePrompt.isAwaitingResumeConfirmation(runtime.lifecycle.liveScreenText),
                  hasNewInputForBlockedGoal(session) else { continue }
            let binding = SessionGoalBinding(session)
            let pid = runtime.lifecycle.processIdentifier, generation = runtime.lifecycle.userInputGeneration
            // The input that releases the hold must still wait, up to the confirming key.
            let current: @MainActor @Sendable () -> Bool = {
                CockpitGlobalStopPolicy.shared.isCurrent(permit) && runtimeStore.runtime(for: session.id) === runtime
                    && runtime.lifecycle.processIdentifier == pid && runtime.lifecycle.userInputGeneration == generation
                    && workspaceSessions.contains { $0.id == session.id && binding.matches($0) }
                    && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil
                    && CockpitWorkerLinks.shared.queuedInputs[session.id]?.isEmpty == false
                    && hasNewInputForBlockedGoal(session)
            }
            let controller = orchestration
            BlockedGoalPickerRelease.inFlight.insert(session.id)
            Task {
                defer { BlockedGoalPickerRelease.inFlight.remove(session.id) }
                guard let goal = try? await commands.readThreadGoal(accountID: session.accountID, threadID: thread),
                      goal.state == .blocked, current() else { return }
                let resumed = await (try? waitForGoalResumePrompt(
                    session, runtime: runtime, expectedGoal: goal, current: current,
                    authorizeEffect: { @MainActor in
                        guard await controller?.quotaPermitsGoalResume(accountID: session.accountID) ?? true,
                              current() else { throw SessionInputNotWanted() }
                    },
                )) == true
                let id = session.id.rawValue.uuidString
                CockpitOrchestrationLog.logger
                    .notice(
                        "held blocked goal resumed for new input \(id, privacy: .public): \(resumed, privacy: .public)",
                    )
            }
        }
    }
}
