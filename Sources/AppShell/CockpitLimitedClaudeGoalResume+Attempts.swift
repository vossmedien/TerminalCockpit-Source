import CoreDomain
import Foundation

/// What keeps the limited-goal resume from looping: attempts measured from the attempt itself, the account the
/// limit was reported on, and the user's own process stop (review of TC#117, findings 1 and 2).
extension CockpitLimitedClaudeGoalResume {
    nonisolated static let firstRetry: TimeInterval = 30 * 60
    nonisolated static let longestRetry: TimeInterval = 6 * 60 * 60
    static let userStopsKey = "cockpit.limited-goal.user-stops"
    static let limitedOnKey = "cockpit.limited-goal.limited-on"
    /// A transcript line written while the stop was under way still belongs to the stopped process.
    nonisolated static let stopTolerance: TimeInterval = 60
    nonisolated static let userStopMemory: TimeInterval = 30 * 24 * 60 * 60
    /// Attempts per series that meet the limit again without the tile going on: 0, 30 min, 1, 2, 4 h and then
    /// every 6 h, about a day. Then the Cockpit stops and says so once (TC#140).
    nonisolated static let maxAttempts = 8

    /// No wait before the first attempt; then 30 min, doubling up to 6 h until the tile works again. A model's
    /// own week can be empty while its account's reading shows room, and every attempt would only meet the
    /// limit again.
    nonisolated static func backoff(after attempts: Int) -> TimeInterval {
        guard attempts > 0 else { return 0 }
        return min(firstRetry * pow(2, Double(attempts - 1)), longestRetry)
    }

    /// Kept across launches, for 30 days: a tile the user stopped is not reopened by the next run either.
    static func recordUserStop(_ session: SessionID, at date: Date = Date(), defaults: UserDefaults = .cockpit) {
        let oldest = date.addingTimeInterval(-userStopMemory).timeIntervalSinceReferenceDate
        var stored = (defaults.dictionary(forKey: userStopsKey) as? [String: Double] ?? [:])
            .filter { $0.value >= oldest }
        stored[session.rawValue.uuidString] = date.addingTimeInterval(stopTolerance).timeIntervalSinceReferenceDate
        defaults.set(stored, forKey: userStopsKey)
    }

    static func userStoppedAt(_ session: SessionID, defaults: UserDefaults = .cockpit) -> Date? {
        let stored = defaults.dictionary(forKey: userStopsKey) as? [String: Double]
        return stored?[session.rawValue.uuidString].map(Date.init(timeIntervalSinceReferenceDate:))
    }

    /// The account each tile was on when its limit was first seen, kept across launches: the reset Claude
    /// named holds only there, never on the account a switch moved the tile to before a restart.
    static func limitedOn(_ session: SessionID, defaults: UserDefaults = .cockpit) -> AccountID? {
        let stored = defaults.dictionary(forKey: limitedOnKey) as? [String: String]
        return stored?[session.rawValue.uuidString].flatMap(UUID.init(uuidString:)).map(AccountID.init(rawValue:))
    }

    static func setLimitedOn(_ account: AccountID?, for session: SessionID, defaults: UserDefaults = .cockpit) {
        var stored = defaults.dictionary(forKey: limitedOnKey) as? [String: String] ?? [:]
        guard stored[session.rawValue.uuidString] != account?.rawValue.uuidString else { return }
        stored[session.rawValue.uuidString] = account?.rawValue.uuidString
        defaults.set(stored, forKey: limitedOnKey)
    }
}

extension CockpitRootView {
    func limitedGoalFacts(
        _ session: WorkspaceSession, transcript: CockpitLimitedClaudeGoalResume.TranscriptFacts,
    ) -> CockpitLimitedClaudeGoalResume.Facts {
        typealias Resume = CockpitLimitedClaudeGoalResume
        let working = session.isOpenCodeSession ? sessionStatus(for: session).isBusy
            : ClaudeActivityMonitor.shared.working.contains(session.id)
        // Only a tile that went on past its limit counts as recovered; its own short turn that met the limit
        // again does not reset the wait.
        if !transcript.heldByLimit, !transcript.endedMidGoal {
            Resume.clearRecord(session.id)
            Resume.setLimitedOn(nil, for: session.id)
        } else if transcript.heldByLimit, Resume.limitedOn(session.id) == nil {
            Resume.setLimitedOn(session.accountID, for: session.id)
        }
        let record = Resume.record(session.id)
        return .init(
            running: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true, working: working,
            transcript: transcript, accountHasRoom: limitedGoalAccountHasRoom(session.accountID),
            lastContinued: CockpitInterruptedGoalMemory.lastContinued(session.id),
            limitedHereUntil: Resume.limitedOn(session.id) == session.accountID ? transcript.limitResetsAt : nil,
            userStoppedAt: Resume.userStoppedAt(session.id), lastAttemptAt: record?.lastAttemptAt,
            attempts: record?.count ?? 0, capNoticed: record?.capNoticed ?? false,
            parkNoticedUntil: record?.parkNoticedUntil,
        )
    }

    /// One notice per named reset: the tile waits for it and goes on by itself.
    func noteLimitedGoalParking(_ session: WorkspaceSession, facts: CockpitLimitedClaudeGoalResume.Facts) {
        guard let reset = CockpitLimitedClaudeGoalResume.parking(facts, now: Date()),
              CockpitLimitedClaudeGoalResume.claimParkNotice(session.id, until: reset) else { return }
        let time = reset.formatted(date: .omitted, time: .shortened)
        let line = "limited goal \(session.id.rawValue.uuidString) parked until \(reset.ISO8601Format())"
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        CockpitSessionNotices.post(.init(
            kind: .limitSwitch, title: String(localized: "\(session.session): geparkt bis \(time)", bundle: .main),
            body: String(
                localized: "Das Konto steht am Limit. Die Sitzung wartet bis zum Reset und läuft dann selbst weiter.",
                bundle: .main,
            ),
        ), sessionID: session.id)
    }

    /// The cap of the series: recorded before the notice, so it goes out exactly once, across launches too.
    func noteLimitedGoalGivenUp(_ session: WorkspaceSession) {
        guard CockpitLimitedClaudeGoalResume.claimCapNotice(session.id) else { return }
        let attempts = CockpitLimitedClaudeGoalResume.maxAttempts
        let line = "limited goal \(session.id.rawValue.uuidString) given up after \(attempts) attempts"
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        CockpitSessionNotices.post(.init(
            kind: .stalled, title: String(localized: "\(session.project): Fortsetzen eingestellt", bundle: .main),
            body: String(
                localized: """
                \(session.session) kam nach \(attempts) automatischen Fortsetzungen nicht weiter (Kontolimit oder \
                Abbruch mitten im Ziel). Das Cockpit setzt sie nicht mehr selbst fort; bitte Konto oder Ziel prüfen.
                """,
                bundle: .main,
            ),
        ), sessionID: session.id)
    }
}
