import ClaudeCLIAdapter
import CoreDomain
import Foundation

/// The rule for old receipts: what stayed unproven for 72 hours is closed, and nothing is sent. October
/// left 869 of them, probed forever, some holding tiles awake (1.11.2026); a worker's report addressed
/// to a tile that moved on could never settle and repeated its journal conflict all day.
@MainActor
enum CockpitStaleInstructionRetirement {
    static let interval: TimeInterval = 6 * 60 * 60
    /// After a long pause everything looks old: reconciliation gets its passes before the first sweep.
    static let startGrace: TimeInterval = 30 * 60
    static var nextRun: Date?

    /// The first call after a launch only sets the clock.
    static func claimRun(at now: Date) -> Bool {
        guard let due = nextRun else {
            nextRun = now.addingTimeInterval(startGrace)
            return false
        }
        guard now >= due else { return false }
        nextRun = now.addingTimeInterval(interval)
        return true
    }

    /// An old start whose tile is still open keeps its receipt: that tile may yet bind it or still work
    /// under it, and the receipt holds its capacity and its one late brief.
    nonisolated static func retires(_ receipt: NativeInstructionReceipt, tileOpen: Bool, at date: Date) -> Bool {
        receipt.canRetireAsStale(at: date) && (receipt.launchPlan == nil || !tileOpen)
    }
}

extension CockpitRootView {
    /// Runs after the workspace is restored: before that every reserved tile would look closed.
    func retireStaleNativeInstructions(now: Date = Date()) async {
        typealias Retirement = CockpitStaleInstructionRetirement
        // Under the launch hold the clock does not even start: nothing waiting is retired.
        guard !workspaceSessions.isEmpty, !recoveryDecisionGate.holdsAutomaticWork,
              Retirement.claimRun(at: now) else { return }
        let journal = NativeInstructionJournal.shared
        let open = Set(bulkRuntimeSessions.map(\.id))
        let stale = journal.records.values.filter {
            Retirement.retires($0.receipt, tileOpen: open.contains($0.receipt.target.sessionID), at: now)
        }
        var retired = 0
        for record in stale {
            let closed = await (try? journal.retireStale(record)) ?? false
            retired += closed ? 1 : 0
        }
        guard !stale.isEmpty else { return }
        CockpitOrchestrationLog.logger.notice("stale receipts retired: \(retired) of \(stale.count)")
    }

    /// Resolves a `.held` peer brief if approved in the tile, keeps waiting while live, or retires it once orphaned.
    func reconcileHeldPeerBrief(
        _ record: NativeInstructionRecord, session: WorkspaceSession?, sendingAt: Date,
    ) async -> Bool {
        let intentID = record.receipt.intentID
        let journal = NativeInstructionJournal.shared
        let expectedThread = record.receipt.target.threadID ?? record.receipt.observedThreadID
        if let session, session.accountID == record.receipt.target.accountID,
           session.projectID == record.receipt.target.projectID, let threadID = session.threadID,
           expectedThread.map({ $0 == threadID }) ?? true {
            if let turnID = try? await nativeInstructionTurnID(record, session: session, since: sendingAt),
               await (try? journal.transition(
                   intentID, to: .accepted, detail: "Die native Session hat die gehaltene Eingabe angenommen.",
                   observedThreadID: threadID, nativeTurnID: turnID, expectedReceipt: record.receipt,
               )) != nil {
                await observeNativeGoalInstruction(intentID)
                return true
            }
            if runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
               await Self.matchesNativeTarget(record.receipt, actual: nativeInstructionTarget(session)) {
                return false
            }
        }
        let targetID = record.receipt.target.sessionID
        let runtimeRunning = session.map { runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true } ?? false
        guard let reason = Self.orphanedHeldRetirementReason(
            session: session, runtimeRunning: runtimeRunning, targetSessionID: targetID,
            bootstrapped: didBootstrapWorkspace,
        ) else { return false }
        if await (try? journal.retireOrphanedHeld(record, reason: reason)) == true {
            CockpitOrchestrationLog.logger.notice(
                "orphaned held peer brief \(intentID, privacy: .public) retired: \(reason, privacy: .public)",
            )
        }
        return false
    }

    /// Retires `.held` peer briefs only once launch restore settled and the target tile is not restoring/opening.
    static func orphanedHeldRetirementReason(
        session: WorkspaceSession?, runtimeRunning: Bool, targetSessionID: SessionID,
        bootstrapped: Bool, restoreSettled: Bool = CockpitOrphanSweep.restoreSettled,
    ) -> String? {
        guard bootstrapped, restoreSettled,
              !CockpitRestoreInFlight.sessions.contains(targetSessionID),
              CockpitSessionReopenControl.openingTargets[targetSessionID] == nil else { return nil }
        guard session != nil else { return "Zielkachel geschlossen" }
        return runtimeRunning ? "Thread oder Bindung gewechselt" : "Laufzeit beendet oder neu gestartet"
    }

    func claudeTurnID(
        _ record: NativeInstructionRecord, session: WorkspaceSession, threadID: String, since: Date,
    ) async -> String? {
        guard let conversation = UUID(uuidString: threadID) else { return nil }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        if record.receipt.isHeldPeerBrief,
           let peerTurn = await Task.detached(priority: .utility, operation: {
               ClaudePeerTranscript.acceptedTurnID(
                   carrying: record.text, since: since, sessionID: conversation,
                   workingDirectory: directory, configurationDirectory: configuration,
               )
           }).value {
            return peerTurn
        }
        if record.receipt.phase == .submitted,
           await Self.matchesNativeTarget(record.receipt, actual: nativeInstructionTarget(session)) {
            let url = ClaudeTranscriptStore.transcriptURL(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
            )
            return await ClaudeAcceptanceScans.shared.recordID(
                proving: record.text, for: record.receipt.receiptID, in: url, since: since,
            )
        }
        return await Task.detached(priority: .utility) {
            ClaudeTranscript.read(
                sessionID: conversation, workingDirectory: directory,
                configurationDirectory: configuration, tailBytes: 300_000,
            )
        }.value?.messages.first {
            $0.role == .user && ($0.date ?? .distantPast) >= since
                && ClaudeInstructionRecord.proves($0.text, sent: record.text)
        }?.recordID
    }
}

extension NativeInstructionJournal {
    /// The caller's rule held for this exact receipt: the compare-and-swap refuses one that moved since.
    func retireStale(_ record: NativeInstructionRecord) async throws -> Bool {
        guard record.receipt.canRetireAsStale(at: Date()) else { return false }
        try await transition(
            record.receipt.intentID, to: .failed, detail: NativeInstructionReceipt.retiredStaleDetail,
            expectedReceipt: record.receipt,
        )
        return true
    }

    /// Retires a `.held` peer brief once its target tile has exited, closed, or moved past the bound session.
    func retireOrphanedHeld(_ record: NativeInstructionRecord, reason: String) async throws -> Bool {
        guard record.receipt.canRetireOrphanedHeld() else { return false }
        try await transition(
            record.receipt.intentID, to: .failed,
            detail: NativeInstructionReceipt.retiredOrphanedHeldPrefix + reason,
            expectedReceipt: record.receipt,
        )
        return true
    }
}
