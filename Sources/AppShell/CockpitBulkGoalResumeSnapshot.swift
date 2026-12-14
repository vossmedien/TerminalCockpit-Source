import CockpitInboxFeature
import CodexAPI
import CryptoKit
import Foundation
import ProjectFeature

extension CockpitRootView {
    /// Membership is frozen before the first await; native read times are recorded per row.
    func freezeBulkGoalResume(_ receipt: BulkGoalResumeReceipt) -> BulkGoalResumeReceipt {
        var result = receipt
        result.phase = .capturing
        result.snapshotStartedAt = Date()
        let visible = Set(workspaceTiles.visibleSessions(in: workspaceSessions).map(\.id))
        let sessions = workspaceSessions.filter {
            visible.contains($0.id) || runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
        }
        result.items = sessions.map { session in
            BulkGoalResumeItem(
                projectID: session.projectID.rawValue.uuidString, sessionID: session.id.rawValue.uuidString,
                accountID: session.accountID.rawValue.uuidString,
                historyAccountID: session.effectiveHistoryAccountID.rawValue.uuidString,
                threadID: session.threadID, cwd: session.path,
            )
        }
        return result
    }

    func captureBulkGoalResumeItem(
        _ original: BulkGoalResumeItem, session: WorkspaceSession,
    ) async -> BulkGoalResumeItem {
        var item = original
        do {
            guard session.providerDescriptor.supportsCodexGoalProtocol else {
                item.finish(.skipped, "UNSUPPORTED_PROVIDER"); return item
            }
            guard let thread = session.threadID, let commands = sessionCommands else {
                item.finish(.skipped, "NO_NATIVE_THREAD"); return item
            }
            let goal = try await commands.readThreadGoal(accountID: session.accountID, threadID: thread)
            item.observedAt = Date(); item.nativeState = goal?.state.rawValue
            guard let goal else { item.finish(.skipped, "NO_NATIVE_GOAL"); return item }
            item.tokenBudget = goal.tokenBudget
            guard [.blocked, .usageLimited].contains(goal.state) else {
                item.finish(.skipped, "NATIVE_STATE_" + goal.state.rawValue); return item
            }
            guard let createdAt = goal.createdAt else {
                item.finish(.refused, "GOAL_IDENTITY_UNAVAILABLE"); return item
            }
            item.resume = try SessionReopenRequest(
                id: item.id, sessionID: item.sessionID, accountID: item.accountID,
                expectedThreadID: thread, expectedWorkingDirectory: item.cwd, origin: .app,
            ).resumingGoal(
                createdAt: createdAt,
                objectiveSHA256: SHA256.hash(data: Data(goal.objective.utf8))
                    .map { String(format: "%02x", $0) }.joined(),
            )
            try requireBulkGoalResumeItem(item)
            if runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true {
                item.reopen = try SessionReopenRequest(
                    id: UUID().uuidString, sessionID: item.sessionID, accountID: item.accountID,
                    expectedThreadID: thread, expectedWorkingDirectory: item.cwd, origin: .app,
                )
            }
        } catch { item.finish(.refused, error.localizedDescription) }
        return item
    }

    /// A read-only preflight, followed by the existing single-session consumer's final fences.
    func requireBulkGoalResumeItem(_ item: BulkGoalResumeItem) throws {
        guard let session = workspaceSessions.first(where: {
            $0.id.rawValue.uuidString == item.sessionID && $0.accountID.rawValue.uuidString == item.accountID
                && $0.projectID.rawValue.uuidString == item.projectID
                && $0.threadID == item.threadID && $0.path == item.cwd
                && $0.effectiveHistoryAccountID.rawValue.uuidString == item.historyAccountID
        }) else { throw NativeControlError("TARGET_CHANGED: account/thread/CWD/history binding drift.") }
        _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        try CockpitScopeStopLatch.shared.requireAllowed(session: session.id, project: session.projectID)
        try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
        guard !CockpitManualGoalPauses.holds(session) else { throw NativeControlError("MANUAL_GOAL_PAUSE") }
        guard !requiresImportedSessionReview(session) else { throw NativeControlError("IMPORT_REVIEW_REQUIRED") }
        guard !questionCenter.all.contains(where: { $0.sessionID == session.id }),
              !ClaudeActivityMonitor.shared.asksInProse(session.id) else {
            throw NativeControlError("OPEN_QUESTION")
        }
        guard ClaudeUnsentMessages.pending[session.id] == nil,
              CockpitWorkerLinks.shared.queuedInputs[session.id, default: []].isEmpty,
              !CockpitWorkerLinks.shared.deliveringInputs.contains(session.id) else {
            throw NativeControlError("PENDING_INPUT")
        }
        if let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.showsLiveScreen {
            guard SessionGoalResumeInput.isIdleComposer(
                full: runtime.lifecycle.liveScreenText, typed: runtime.lifecycle.liveTypedScreenText,
            ) else { throw NativeControlError("DRAFT_OR_NONIDLE_COMPOSER") }
        }
    }
}
