import AutomationDomain
import CoreDomain
import Foundation

extension CockpitRootView {
    /// Only this run's own finished local worker may enter the existing managed stop/reconnect path.
    func connectCompletedScheduledWorker(_ record: NativeInstructionRecord, run: ScheduledRun) async -> Bool {
        let receipt = record.receipt
        if receipt.target.engineIdentifier == "claude" {
            return await superviseCompletedScheduledClaudeWorker(record, run: run)
        }
        guard case .project = run.actionSnapshot.target,
              record.workDraft != nil, receipt.target.engineIdentifier == "codex",
              let session = try? scheduledWorkerSession(run.actionSnapshot, run),
              session.id == receipt.target.sessionID,
              !requiresImportedSessionReview(session),
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              lifecycle.isRunning, let originalPID = lifecycle.processIdentifier,
              let threadID = session.threadID, let turnID = receipt.nativeTurnID,
              orchestration?.currentContext(forSession: session.id) == nil else { return false }
        let keystroke = lifecycle.lastUserKeystroke
        do {
            try await CockpitTypingLock.tryRun(session.id) {
                try await connectManagedSession(session, selecting: false, authorize: {
                    try await authorizeScheduledWorkerConnection(
                        record, run: run, session: session, originalPID: originalPID, keystroke: keystroke,
                        threadID: threadID, turnID: turnID,
                    )
                })
            }
            return orchestration?.currentContext(forSession: session.id)?.identity.threadID == threadID
        } catch { return false }
    }

    private func authorizeScheduledWorkerConnection(
        _ record: NativeInstructionRecord, run: ScheduledRun, session: WorkspaceSession,
        originalPID: Int32, keystroke: Date?, threadID: String, turnID: String,
    ) async throws {
        guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              !CockpitRunningSessionMemory.isOrchestrationPausedByUser,
              orchestration?.isPaused == false, orchestration?.state.settings.mode == .steer,
              let commands = sessionCommands,
              let result = try await commands.nativeTurnResult(
                  accountID: session.accountID, threadID: threadID, turnID: turnID,
              ), result.lookup == .found, result.status == .completed,
              try await !commands.nativeTurnIsActive(accountID: session.accountID, threadID: threadID) else {
            throw SessionInputNotReady()
        }
        if let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: threadID),
           goal.state != .complete {
            throw SessionInputNotReady()
        }
        guard let current = try await NativeInstructionJournal.shared.lookup(record.receipt.intentID),
              current == record,
              let actual = try? scheduledWorkerSession(run.actionSnapshot, run),
              actual.id == session.id, actual.accountID == session.accountID, actual.threadID == threadID,
              actual.model == session.model, actual.reasoning == session.reasoning,
              actual.permissions == session.permissions, actual.memory == session.memory,
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              lifecycle.processIdentifier == nil || lifecycle.processIdentifier == originalPID,
              lifecycle.lastUserKeystroke == keystroke,
              !questionCenter.waitingSessionIDs.contains(session.id),
              !ClaudeActivityMonitor.shared.asksInProse(session.id),
              ClaudeInputBox.draft(in: lifecycle.liveInputScreenText) == nil else {
            throw SessionInputNotReady()
        }
        if lifecycle.isRunning, await !takesQueuedInput(actual, lifecycle: lifecycle) {
            throw SessionInputNotReady()
        }
    }

    /// A Claude worker stays running: the existing transcript-based supervision attaches its context
    /// without stopping the process, and only after this run's own accepted turn has completed.
    private func superviseCompletedScheduledClaudeWorker(_ record: NativeInstructionRecord, run: ScheduledRun) async
        -> Bool {
        let receipt = record.receipt
        guard case .project = run.actionSnapshot.target, record.workDraft != nil,
              let session = try? scheduledWorkerSession(run.actionSnapshot, run),
              session.id == receipt.target.sessionID, session.isClaudeSession,
              session.accountID == receipt.target.accountID, session.projectID == receipt.target.projectID,
              let threadID = session.threadID, receipt.observedThreadID == threadID,
              let turnID = receipt.nativeTurnID, scheduledClaudeSupervisionAllowed(session),
              let result = await CockpitClaudeNativeTurnResult.read(
                  threadID: threadID, turnID: turnID, workingDirectory: URL(fileURLWithPath: session.path),
                  configurationDirectory: ClaudeAccountsController.shared
                      .configurationDirectory(for: session.accountID),
              ), result.lookup == .found, result.status == .completed,
              let current = try? await NativeInstructionJournal.shared.lookup(receipt.intentID), current == record,
              let actual = workspaceSessions.first(where: { $0.id == session.id }),
              actual.accountID == session.accountID, actual.projectID == session.projectID,
              actual.threadID == threadID, actual.path == session.path, actual.model == session.model,
              actual.reasoning == session.reasoning, actual.permissions == session.permissions,
              scheduledClaudeSupervisionAllowed(actual) else { return false }
        await superviseClaudeSession(actual, selecting: false)
        return orchestration?.currentContext(forSession: session.id)?.identity.threadID == threadID
    }

    private func scheduledClaudeSupervisionAllowed(_ session: WorkspaceSession) -> Bool {
        isPrimaryWindow && !CockpitRunningSessionMemory.isTerminating
            && !CockpitRunningSessionMemory.isOrchestrationPausedByUser
            && orchestration?.isPaused == false && orchestration?.state.settings.mode == .steer
            && orchestration?.currentContext(forSession: session.id) == nil
    }
}
