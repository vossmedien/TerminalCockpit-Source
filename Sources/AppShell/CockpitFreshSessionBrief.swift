import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

/// A worker's first brief proven never taken in, even after its one redelivery, goes once to a fresh session
/// of the same tile: Claude stops, starts again with a new conversation, and the brief waits for its prompt
/// (TC#153). Only a loss after that is a failed start (`CockpitReportFollowUp.failedStart`).
@MainActor
enum CockpitFreshSessionBriefs {
    /// Briefs whose fresh session is being started; another pass leaves them alone meanwhile.
    static var inFlight = Set<String>()
    /// How long the fresh process may take to name its conversation and process revision.
    static let bindWait: Duration = .seconds(60)
    static let bindPoll: Duration = .seconds(1)
}

extension CockpitRootView {
    /// True when the brief was queued again in a fresh session; false leaves its loss to be shown.
    func redeliverInFreshSession(_ receipt: NativeInstructionReceipt, session: WorkspaceSession) async -> Bool {
        let intentID = receipt.intentID
        guard session.isClaudeSession, !ClaudeAccountsController.shared.isAPI(session.accountID),
              receipt.target.sessionID == session.id, !Self.claudeTurnRuns(session),
              CockpitFreshSessionBriefs.inFlight.insert(intentID).inserted else { return false }
        defer { CockpitFreshSessionBriefs.inFlight.remove(intentID) }
        do {
            // The redelivered send stands `submitted` (typed, never taken in) or `unknown`; the fresh session
            // starts from `unknown`, the outcome it really had.
            var probe = receipt
            probe.phase = .unknown
            guard probe.canRedeliverInFreshSession else { return false }
            let unsent = receipt.phase == .submitted ? try await NativeInstructionJournal.shared.transition(
                intentID, to: .unknown, detail: "Eingegeben, aber von Claude weder quittiert noch aufgezeichnet.",
                expectedReceipt: receipt,
            ) : receipt
            guard unsent.canRedeliverInFreshSession else { return false }
            CockpitOrchestrationLog.logger.notice(
                "brief \(intentID, privacy: .public) still not taken in; starting a fresh session for it",
            )
            let fresh = try await restartClaudeInFreshConversation(session)
            let target = try await freshSessionTarget(fresh)
            let record = try await NativeInstructionJournal.shared.redeliverInFreshSession(
                intentID, expected: unsent, to: target,
            )
            CockpitUndeliveredBriefs.scans[intentID] = nil
            await noteFreshSessionThread(record.receipt, threadID: target.threadID)
            CockpitOrchestrationLog.logger.notice(
                "brief \(intentID, privacy: .public) queued in its fresh session",
            )
            return true
        } catch {
            let reason = error.localizedDescription
            CockpitOrchestrationLog.logger.error(
                "brief \(intentID, privacy: .public) fresh session refused: \(reason, privacy: .public)",
            )
            return false
        }
    }

    /// The same tile, model, effort, folder and rights; only the process and the conversation are new. Only a
    /// worker still running exactly as the brief found it: a tile changed, closed or stopped meanwhile stays so.
    private func restartClaudeInFreshConversation(_ session: WorkspaceSession) async throws -> WorkspaceSession {
        let permit = try scopeWorkPermit(session.id, session.projectID)
        try requireClaudeRelaunch(session, permit: permit)
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning else {
            throw NativeControlError("Der Worker läuft nicht mehr; keine frische Session.")
        }
        try await runtime.lifecycle.stop()
        try requireClaudeRelaunch(session, permit: permit)
        ClaudeUsageBridge.clearStatusLine(forTile: session.id.rawValue)
        let fresh = session.restoredClaudeSession(conversation: UUID().uuidString.lowercased())
        replaceWorkspaceSession(fresh)
        guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
        return try await restoreClaudeSessionResult(fresh, focusAfterRestore: false).requireClaudeLaunch()
    }

    /// The fresh process once it runs under the new conversation; the brief binds to exactly that.
    private func freshSessionTarget(_ fresh: WorkspaceSession) async throws -> NativeInstructionTarget {
        let clock = ContinuousClock(), deadline = clock.now.advanced(by: CockpitFreshSessionBriefs.bindWait)
        while clock.now < deadline {
            if let current = workspaceSessions.first(where: { $0.id == fresh.id }), current.threadID == fresh.threadID {
                let target = await nativeInstructionTarget(current)
                if target.runtimeRevision != nil, target.threadID == fresh.threadID {
                    return target
                }
            }
            try await Task.sleep(for: CockpitFreshSessionBriefs.bindPoll)
        }
        throw NativeControlError("Die frische Claude-Session meldete keinen laufenden Prozess.")
    }

    /// The delegation's receipt names the conversation the worker now runs in.
    private func noteFreshSessionThread(_ receipt: NativeInstructionReceipt, threadID: String?) async {
        let prefix = FirstBriefHolds.intentPrefix, inbox = DelegationInbox.standard
        guard receipt.intentID.hasPrefix(prefix), let threadID else { return }
        let delegation = String(receipt.intentID.dropFirst(prefix.count))
        await Task.detached(priority: .utility) {
            guard var current = inbox.externalReceipt(id: delegation), current.state == .started else { return }
            current.threadID = threadID
            current.updatedAt = Date()
            try? inbox.save(current)
        }.value
    }
}
