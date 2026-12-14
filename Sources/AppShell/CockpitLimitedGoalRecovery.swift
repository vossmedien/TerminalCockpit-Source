import CoreDomain
import Foundation

/// A Codex goal stopped at its account's limit stayed `usageLimited` after the quota came back: only
/// a switch resumed it, and with no group member free (31.10.2026, PS5ModBridge and bmos workers, two
/// days) nothing did. A recovered account continues the goal where it is, through the same durable
/// resume port, once per limit stretch. A limit the account's reading does not show (one model's own
/// week) proves itself by limiting again and then takes the ordinary switch.
@MainActor
enum CockpitLimitedGoalRecovery {
    enum Step: Equatable {
        case attempt
        case settling
        case exhausted
    }

    nonisolated static let settleInterval: TimeInterval = 5 * 60
    /// An attempt outlives the brief run it starts; a limit an hour later is still the same stretch.
    nonisolated static let stretch: TimeInterval = 6 * 60 * 60
    static var attempts: [SessionID: Date] = [:]

    nonisolated static func accountRecovered(remaining: Double?, reachedReserve: Bool, blocked: Bool) -> Bool {
        !reachedReserve && !blocked && (remaining ?? 0) > 0
    }

    static func expireAttempts(now: Date) {
        attempts = attempts.filter { now.timeIntervalSince($0.value) < stretch }
    }

    nonisolated static func step(lastAttempt: Date?, now: Date) -> Step {
        guard let lastAttempt else { return .attempt }
        return now.timeIntervalSince(lastAttempt) < settleInterval ? .settling : .exhausted
    }
}

extension CockpitRootView {
    /// The subjects that may switch now; a goal on a recovered account continues in place instead.
    func limitSwitchPending(_ subjects: [WorkspaceSession]) async -> [WorkspaceSession] {
        CockpitLimitedGoalRecovery.expireAttempts(now: Date())
        var pending: [WorkspaceSession] = []
        for session in subjects {
            if await continuesLimitedGoalInPlace(session) {
                continue
            }
            if CockpitLimitSwitch.isNewEpisode(session.id, account: session.accountID) {
                pending.append(session)
            }
        }
        return pending
    }

    private func continuesLimitedGoalInPlace(_ session: WorkspaceSession) async -> Bool {
        guard !session.isClaudeSession, CockpitLimitedGoalRecovery.accountRecovered(
            remaining: fallbackRemaining(session.accountID), reachedReserve: sourceQuotaIsExhausted(session.accountID),
            blocked: CockpitAccountWorkReserve.shared.blocked[session.accountID] != nil,
        ) else { return false }
        let now = Date()
        switch CockpitLimitedGoalRecovery.step(lastAttempt: CockpitLimitedGoalRecovery.attempts[session.id], now: now) {
        case .settling: return true
        case .exhausted: return false
        case .attempt:
            guard let thread = session.threadID, let commands = sessionCommands,
                  let goal = try? await commands.readThreadGoal(accountID: session.accountID, threadID: thread),
                  goal.state == .usageLimited else { return false }
            CockpitLimitedGoalRecovery.attempts[session.id] = now
            return await resumeUsageLimitedGoal(session.id)
        }
    }
}

/// TC#29: the owner note promises that a waiting worker goes on by itself once an account has quota again. An
/// OpenCode tile without a target account did not: its limit episode lapsed after an hour and left it idle, the
/// in-place recovery above reads only Codex goals and the limited-goal resume took only Claude. It now takes
/// running OpenCode tiles too, with the same settle, backoff, cap and notices: the observed provider limit is
/// the interruption, and the tile parks until its account's limit window ends, then waits out the backoff.
extension CockpitLimitedClaudeGoalResume {
    /// Goal states of the OpenCode goal plugin that still owe work; a paused goal is the user's.
    nonisolated static let openCodeOpenGoals: Set<String> = ["active", "usageLimited"]

    nonisolated static func openCodeFacts(
        goalStatus: String?, objective: String?, limitObservedAt: Date?, limitUntil: Date?,
    ) -> TranscriptFacts {
        let open = goalStatus.map(openCodeOpenGoals.contains) ?? false
        return .init(
            heldByLimit: open && limitObservedAt != nil, hasActiveGoal: goalStatus == "active",
            condition: objective, lastActivity: limitObservedAt, limitResetsAt: limitUntil,
        )
    }

    /// One continuation per tile and interruption: a retry admits the same OpenCode message once.
    nonisolated static func openCodeContinuationKey(session: SessionID, interruptedAt: Date) -> String {
        "limited-goal/v1|\(session.rawValue.uuidString)|\(interruptedAt.timeIntervalSinceReferenceDate)"
    }
}

extension CockpitRootView {
    /// Claude's stored goal, or an open OpenCode goal on a running process whose limit reading is current: a
    /// stopped OpenCode tile is not reopened here.
    func limitedGoalOpen(_ session: WorkspaceSession) -> Bool {
        if session.isClaudeSession {
            return CockpitClaudeGoals.goal(for: session.id) != nil
        }
        guard session.isOpenCodeSession, runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
              limitedOpenCodeReadingCurrent(session),
              let status = CockpitNativeGoalObservation.openCodeGoal(for: session)?.status else { return false }
        return CockpitLimitedClaudeGoalResume.openCodeOpenGoals.contains(status)
    }

    /// The limit observation lives in memory only. Before this launch's first reading, or after an input that
    /// no reading has followed yet, a missing limit says nothing: taking it as "recovered" would clear the
    /// persisted attempts (and so the cap), and a held limit would continue a turn the user just started.
    func limitedOpenCodeReadingCurrent(_ session: WorkspaceSession) -> Bool {
        guard let read = CockpitOpenCodeTurnLimit.lastRead[session.id] else { return false }
        return lastWorkerInput(session.id).map { read >= $0 } ?? true
    }

    /// The limit the tile's own last turn reported (kept until a later turn ends without one) and the end of
    /// its account's limit window, in the resume pass's terms.
    func limitedOpenCodeFacts(
        _ session: WorkspaceSession, now: Date = Date(),
    ) -> CockpitLimitedClaudeGoalResume.TranscriptFacts {
        let observation = CockpitOpenCodeTurnLimit.observations[session.id].flatMap {
            $0.accountID == session.accountID && $0.threadID == session.threadID ? $0 : nil
        }
        let goal = CockpitNativeGoalObservation.openCodeGoal(for: session)
        return CockpitLimitedClaudeGoalResume.openCodeFacts(
            goalStatus: goal?.status, objective: goal?.objective, limitObservedAt: observation?.observedAt,
            limitUntil: AccountInfoAdapters.openCodeFreeLimitUntil(session.accountID, now: now),
        )
    }

    /// Claude through its restart continuation; OpenCode into its own session inbox, never typed. A refused
    /// admission leaves the interruption open, and the next attempt admits the same message.
    func continueLimitedGoal(
        _ session: WorkspaceSession, transcript: CockpitLimitedClaudeGoalResume.TranscriptFacts,
    ) async {
        guard session.isOpenCodeSession else { return continueLimitedClaudeGoal(session, transcript: transcript) }
        guard let interruptedAt = transcript.lastActivity else { return }
        let text = CockpitLimitedClaudeGoalResume.note(account: session.account, condition: transcript.condition)
        let admitted = await admitIntoOpenCode(text, key: CockpitLimitedClaudeGoalResume.openCodeContinuationKey(
            session: session.id, interruptedAt: interruptedAt,
        ), to: session)
        if admitted {
            CockpitInterruptedGoalMemory.record(session.id, at: interruptedAt)
        }
        let line = "limited goal \(session.id.rawValue.uuidString) continues on \(session.account): "
            + (admitted ? "admitted" : "not admitted")
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
    }
}
