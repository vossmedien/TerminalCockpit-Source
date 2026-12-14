import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import CryptoKit
import Foundation

/// A Claude tile with an open goal and no report that stopped at its account's limit, or whose process ended
/// mid-goal, goes on by itself once the account it is bound to has room again: after a switch to such an
/// account or at its own account's reset. On 16./17.11.2026 ten workers stood 11–23 h (TC#117): the limit
/// switch moves only running tiles, `resumeUsageLimitedGoal` and the in-place recovery are Codex-only,
/// `ClaudeInterruptedGoal` leaves a goal held by a limit out, and a runtime switch onto the account a stopped
/// tile already had ("unverändert") started nothing.
@MainActor
enum CockpitLimitedClaudeGoalResume {
    enum Step: Equatable {
        case none
        /// A running tile at its limit: one continuation through the Cockpit's restart path.
        case continueGoal
        /// A tile without process: one reopen through the existing reopen control.
        case reopen
        /// The series used its `maxAttempts` without the tile going on: one notice, then nothing more.
        case giveUp
    }

    /// What one transcript says, cached per file modification: the pass reads only what changed.
    struct TranscriptFacts: Equatable, Sendable {
        var heldByLimit = false
        var endedMidGoal = false
        var hasActiveGoal = false
        var condition: String?
        var lastActivity: Date?
        /// The reset Claude named for its limit, if it named one.
        var limitResetsAt: Date?
    }

    struct Facts: Equatable {
        var running = false
        var working = false
        var transcript = TranscriptFacts()
        var accountHasRoom = false
        var lastContinued: Date?
        /// The reset Claude named, while the tile is still on the account that reported the limit.
        var limitedHereUntil: Date?
        /// When the user last stopped this tile's process ("Lokalen Prozess beenden").
        var userStoppedAt: Date?
        var lastAttemptAt: Date?
        var attempts = 0
        var capNoticed = false
        var parkNoticedUntil: Date?
    }

    nonisolated static let settle: TimeInterval = 5 * 60
    nonisolated static let interval: TimeInterval = 60
    static var lastPass = Date.distantPast
    static var cache: [SessionID: (stamp: Date, facts: TranscriptFacts)] = [:]
    /// Reopens submitted in this run: a refused one is not submitted again every minute.
    static var requested = Set<String>()

    /// Quiet for `settle`, not yet continued for this interruption, and on an account that can carry the work.
    /// A reset Claude named on this account that passed since the last attempt was the wait itself; without
    /// one, the backoff holds. A series that used `maxAttempts` gives up once its last attempt met the limit
    /// again, or, when that attempt left no trace (a reopen types nothing), once its backoff ran out.
    nonisolated static func step(_ facts: Facts, now: Date) -> Step {
        guard let last = settled(facts, now: now) else { return .none }
        let wanted = wantedStep(facts, last: last)
        guard wanted != .none, facts.accountHasRoom, (facts.limitedHereUntil ?? .distantPast) <= now else {
            return .none
        }
        let lastAttempt = facts.lastAttemptAt ?? .distantPast
        guard facts.attempts < maxAttempts else {
            let answered = last > lastAttempt || now.timeIntervalSince(lastAttempt) >= backoff(after: facts.attempts)
            return facts.capNoticed || !answered ? .none : .giveUp
        }
        let resetSinceAttempt = facts.limitedHereUntil.map { $0 > lastAttempt } ?? false
        guard resetSinceAttempt || now.timeIntervalSince(lastAttempt) >= backoff(after: facts.attempts) else {
            return .none
        }
        return wanted
    }

    /// The reset a held tile waits for on its own account, while no parking notice named it yet: the tile
    /// parks until then and goes on by itself, whether or not another account could take it (TC#140).
    nonisolated static func parking(_ facts: Facts, now: Date) -> Date? {
        guard facts.attempts < maxAttempts, let last = settled(facts, now: now), wantedStep(facts, last: last) != .none,
              let reset = facts.limitedHereUntil, reset > now, facts.parkNoticedUntil != reset else { return nil }
        return reset
    }

    private nonisolated static func settled(_ facts: Facts, now: Date) -> Date? {
        guard !facts.working, let last = facts.transcript.lastActivity, now.timeIntervalSince(last) >= settle,
              facts.lastContinued != last else { return nil }
        return last
    }

    private nonisolated static func wantedStep(_ facts: Facts, last: Date) -> Step {
        guard facts.running else {
            // The user's own stop of this process ends it on purpose: only a later interruption goes on.
            if let stopped = facts.userStoppedAt, stopped >= last {
                return .none
            }
            return facts.transcript.heldByLimit || facts.transcript.endedMidGoal ? .reopen : .none
        }
        // A running tile whose goal merely waits is the goal driver's; only a limit stop is continued here.
        return facts.transcript.heldByLimit ? .continueGoal : .none
    }

    /// Claude stopped at a usage limit or a refused credit with its goal still open (paused, or ended by the
    /// limit and kept as interrupted), and has not worked since.
    nonisolated static func facts(of transcript: ClaudeTranscript) -> TranscriptFacts {
        let goalOpen = transcript.hasActiveGoal || transcript.goalCondition != nil
        return .init(
            heldByLimit: goalOpen && !transcript.isGoalCheckCapped
                && (transcript.isUsageLimited(at: .distantPast) || transcript.creditRefused),
            endedMidGoal: ClaudeInterruptedGoal(transcript: transcript) != nil,
            hasActiveGoal: transcript.hasActiveGoal, condition: transcript.goalCondition,
            lastActivity: transcript.lastActivity, limitResetsAt: transcript.usageLimitResetsAt,
        )
    }

    /// The Cockpit's own notice to the tile: why it stopped, what to check, and the goal it goes on with.
    nonisolated static func note(account: String, condition: String?) -> String {
        var text = "Das Kontingent ist wieder verfügbar (\(account)); die Sitzung stand am Kontolimit. "
            + "Zustand kurz prüfen (Arbeitsverzeichnis, Git, beendete Hintergrundaufgaben), dann am aktiven Ziel "
            + "weiterarbeiten."
        if let condition = condition?.trimmingCharacters(in: .whitespacesAndNewlines), !condition.isEmpty {
            text += " Ziel: " + String(condition.prefix(300))
        }
        return text
    }

    /// One reopen per tile, account and interruption: the reopen inbox keeps the receipt under this ID.
    nonisolated static func reopenID(session: SessionID, account: AccountID, interruptedAt: Date) -> String {
        let key = "limited-claude-goal/v1|\(session.rawValue)|\(account.rawValue)|"
            + "\(interruptedAt.timeIntervalSinceReferenceDate)"
        var bytes = Array(SHA256.hash(data: Data(key.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15],
        )).uuidString
    }
}

extension CockpitRootView {
    /// The `limited-goals` slot: closed tiles leave the stop latch, held Claude goals go on.
    func runLimitedWorkUpkeep() async {
        releaseClosedTileStopLocks()
        await closeReportedBoardIntakes()
        await resumeLimitedClaudeGoals()
    }

    /// Once a minute from the `limited-goals` slot: the tiles the limit switch cannot move (no process) or
    /// already moved (now on an account with room) go on here.
    func resumeLimitedClaudeGoals(now: Date = Date()) async {
        guard isPrimaryWindow, didBootstrapWorkspace, !recoveryDecisionGate.holdsAutomaticWork,
              CockpitGlobalStopPolicy.shared.workPermit() != nil, CockpitAccountWorkReserve.shared.usageSettled,
              now.timeIntervalSince(CockpitLimitedClaudeGoalResume.lastPass) >= CockpitLimitedClaudeGoalResume.interval
        else { return }
        CockpitLimitedClaudeGoalResume.lastPass = now
        await CockpitSupersededGuard.shared.refresh()
        let candidates = workspaceSessions.filter(limitedGoalCandidate)
        CockpitLimitedClaudeGoalResume.cache = CockpitLimitedClaudeGoalResume.cache.filter { id, _ in
            candidates.contains { $0.id == id }
        }
        for session in candidates where !Task.isCancelled {
            guard let transcript = await limitedGoalTranscript(session),
                  let current = workspaceSessions.first(where: { $0.id == session.id }),
                  current.accountID == session.accountID, limitedGoalCandidate(current) else { continue }
            let facts = limitedGoalFacts(current, transcript: transcript)
            switch CockpitLimitedClaudeGoalResume.step(facts, now: Date()) {
            case .none:
                noteLimitedGoalParking(current, facts: facts)
            case .giveUp:
                noteLimitedGoalGivenUp(current)
            case .continueGoal:
                CockpitLimitedClaudeGoalResume.noteAttempt(current.id)
                await continueLimitedGoal(current, transcript: transcript)
            case .reopen:
                // The user's restore choice holds here too; at most one new process per pass. An OpenCode
                // tile goes on only while its process runs.
                guard current.isClaudeSession, restorePolicy.recoversRememberedSessions else { continue }
                if await reopenLimitedClaudeTile(current, transcript: transcript) {
                    CockpitLimitedClaudeGoalResume.noteAttempt(current.id)
                    return
                }
            }
        }
    }

    /// A visible worker tile with a stored goal (Claude) or an open goal on a running process (OpenCode, TC#29)
    /// that still owes its work, which neither the user, a stop, a wait, a migration nor a switch in flight holds.
    func limitedGoalCandidate(_ session: WorkspaceSession) -> Bool {
        !isReportedBoardIntake(session.id) && workspaceTiles.isVisible(session.id) && !isProjectLeadTile(session.id)
            && limitedGoalOpen(session) && CockpitClaudeGoalWaits.wait(for: session.id) == nil
            && !userPausedGoal(session) && !scopeStopped(session)
            && !CockpitClaudeMigration.inFlight.contains(session.id)
            && !CockpitRuntimeSwitchTransactions.held.contains(session.id)
            && !CockpitRestoreInFlight.sessions.contains(session.id)
            && ClaudeUnsentMessages.pending[session.id] == nil && !CockpitTypingLock.isHeld(session.id)
            && !CockpitChatDraftStore.hasDraft(session: session.id)
            && limitSwitchOwesWork(session) && supersededRefusal(session) == nil // TC#244
    }

    /// A subscription account with a fresh reading above its reserve: never one billed per use (TC#117).
    /// An OpenCode account reads no quota: past its own limit window it is unproven and counts (TC#29).
    func limitedGoalAccountHasRoom(_ account: AccountID) -> Bool {
        let verdict = limitSwitchQuotaVerdict(account)
        return !accountBillsPerUse(account) && CockpitAccountWorkReserve.shared.blocked[account] == nil
            && targetAccountIsAvailable(account)
            && (verdict == .room || verdict == .unconfirmed && OpenCodeSessionSupport.isOpenCodeAccount(account))
    }

    /// A running worker on a Claude account billed per use whose last turn was refused for credit: it is as
    /// stuck as one at its limit, so the limit pass moves it to a subscription account (191FF8, 46FA28).
    func limitSwitchCreditStranded(_ session: WorkspaceSession) -> Bool {
        session.isClaudeSession && accountBillsPerUse(session.accountID)
            && ClaudeActivityMonitor.shared.creditRefused.contains(session.id)
    }

    private func limitedGoalTranscript(
        _ session: WorkspaceSession,
    ) async -> CockpitLimitedClaudeGoalResume.TranscriptFacts? {
        if session.isOpenCodeSession {
            return limitedOpenCodeFacts(session)
        }
        guard let conversation = session.threadID.flatMap(UUID.init(uuidString:)) else { return nil }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let cached = CockpitLimitedClaudeGoalResume.cache[session.id]
        typealias Read = (Date, CockpitLimitedClaudeGoalResume.TranscriptFacts)
        let read = await Task.detached(priority: .utility) { () -> Read? in
            let url = ClaudeTranscriptStore.transcriptURL(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
            )
            guard let stamp = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate else { return nil }
            if let cached, cached.stamp == stamp {
                return (stamp, cached.facts)
            }
            guard let transcript = ClaudeTranscript.read(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                tailBytes: 300_000,
            ) else { return nil }
            return (stamp, CockpitLimitedClaudeGoalResume.facts(of: transcript))
        }.value
        guard let read else { return nil }
        CockpitLimitedClaudeGoalResume.cache[session.id] = (read.0, read.1)
        return read.1
    }

    /// Recorded before sending, like the restart continuation: a crash in between never sends it twice. A goal
    /// Claude ended at the limit is typed once more by the goal driver on this process.
    func continueLimitedClaudeGoal(
        _ session: WorkspaceSession, transcript: CockpitLimitedClaudeGoalResume.TranscriptFacts,
    ) {
        guard let interruptedAt = transcript.lastActivity else { return }
        CockpitInterruptedGoalMemory.record(session.id, at: interruptedAt)
        if !transcript.hasActiveGoal, let conversation = session.threadID.flatMap(UUID.init(uuidString:)) {
            CockpitClaudeGoals.commandAttempts[conversation] = nil
            CockpitClaudeGoals.commandSent.remove(conversation)
            CockpitClaudeGoals.confirmedGoal.remove(conversation)
        }
        let line = "limited goal \(session.id.rawValue.uuidString) continues on \(session.account)"
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        let condition = transcript.condition ?? CockpitClaudeGoals.goal(for: session.id)
        sendToClaudeWhenReady(
            CockpitLimitedClaudeGoalResume.note(account: session.account, condition: condition), sessionID: session.id,
        )
    }

    /// The reopen control repeats every binding, draft and STOP check before its effect; a goal open when the
    /// process ended continues there, one held by a limit continues on the next pass once the tile runs.
    private func reopenLimitedClaudeTile(
        _ session: WorkspaceSession, transcript: CockpitLimitedClaudeGoalResume.TranscriptFacts,
    ) async -> Bool {
        guard let thread = session.threadID, let interruptedAt = transcript.lastActivity else { return false }
        let id = CockpitLimitedClaudeGoalResume.reopenID(
            session: session.id, account: session.accountID, interruptedAt: interruptedAt,
        )
        guard !CockpitSessionReopenControl.inFlight.contains(id),
              CockpitLimitedClaudeGoalResume.requested.insert(id).inserted,
              let request = try? SessionReopenRequest(
                  id: id, sessionID: session.id.rawValue.uuidString, accountID: session.accountID.rawValue.uuidString,
                  expectedThreadID: thread, expectedWorkingDirectory: session.path, origin: .app,
              ) else { return false }
        let inbox = SessionReopenInbox(inbox: .standard)
        let receipt = try? await Task.detached(priority: .utility) { try inbox.submit(request) }.value
        let line = "limited goal \(session.id.rawValue.uuidString) reopen on \(session.account): "
            + (receipt?.phase.rawValue ?? "refused")
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        return receipt?.phase == .queued
    }
}
