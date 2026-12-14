import CoreDomain
import Foundation
import OrchestrationFeature

/// A running session that reached its usage limit or its account's work reserve moves on its own to
/// the best other account or model, once per limit episode: an episode is the stretch in which a
/// session stays limited on one account. A failed switch is not retried until that stretch ends,
/// so a broken target cannot loop; the user hears of it once.
@MainActor
enum CockpitLimitSwitch {
    /// What an account's quota reading says about a target.
    enum QuotaVerdict: Equatable, Sendable {
        /// A fresh reading above the account's own reserve.
        case room
        /// A fresh reading at or below the reserve: this target cannot take the session.
        case exhausted
        /// No reading, or one older than `claudeUsageFreshness`: not proven, so it ranks last and is
        /// still tried — leaving the session on its exhausted account is the worse outcome, and the
        /// reserve, STOP, scope and model checks fence the switch itself.
        case unconfirmed
    }

    /// The one rule that decides whether a limit switch may start a session on a target. Target choice
    /// and the pre-flight before the source stop both call it, so they cannot contradict each other
    /// (2.11.2026). The source's own account may go on with a model it still offers (Claude's
    /// per-model week); another account must not be reserve-held and must not be proven exhausted.
    /// An account billed per use (API key) is never an automatic target, as a switch group member neither:
    /// on 16.11.2026 nine sessions landed on "Hauptaccount · API-Abrechnung" and stopped there on 402
    /// (TC#117). Only the user's own "Modell/Anbieter wechseln …" leads there.
    nonisolated static func targetCanStart(
        changesAccount: Bool, accountBlocked: Bool, accountAvailable: Bool, quota: QuotaVerdict,
        offersModel: Bool, scopeAllows: Bool, billedPerUse: Bool = false,
    ) -> Bool {
        guard offersModel, scopeAllows, !accountBlocked else { return false }
        guard changesAccount else { return true }
        return !billedPerUse && accountAvailable && quota != .exhausted
    }

    /// A usage limit moves a session only while it runs or is starting. A stopped or sleeping session
    /// is not started for it: the switch that started seven sleeping leads (2.11.2026) was work nobody
    /// asked for, and a sleeping lead without work picks its account at the next real wake instead.
    /// A session that starts straight into its limit is still a subject — its process exists, so the
    /// switch interrupts the start instead of leaving it on an exhausted account.
    nonisolated static func movesSession(running: Bool, starting: Bool) -> Bool {
        running || starting
    }

    /// A usage limit moves a session to another account only for work still owed: MBC 089533/17B7DB/
    /// B478E4/CD0846 and Rosenhof 1FC9D2 (26.10.2026) were reported, merged workers, and the switch woke
    /// each into an empty CLI on another account. A worker that reported and took no prompt since goes
    /// to the existing closure; input waiting for it, or a correction it took after its report, is owed.
    static func owesWork(inputWaiting: Bool, reportedAt: Date?, lastPrompt: Date?) -> Bool {
        guard !inputWaiting, let reportedAt else { return true }
        return lastPrompt.map { $0 > reportedAt } ?? false
    }

    struct Choice: Equatable {
        let provider: String
        let accountID: AccountID
        let alias: String
        let model: String
        let effort: String
    }

    /// The runtime the coordinator runs on, as the fallback when no account offers the same model.
    struct Runtime: Equatable {
        let provider: String
        let model: String
        let effort: String?
    }

    /// An applied switch whose target has not yet run the session free of its limit.
    struct Move: Equatable {
        let account: AccountID
        let at: Date
    }

    /// The account's remaining quota when a session left it, and when.
    struct Departure: Equatable {
        let remaining: Double?
        let at: Date

        /// Until the account's quota reads higher than then (reset or top-up; unknown counts as none),
        /// or, without a readable quota, for `unreadableQuotaCooldown`.
        func holds(current: Double?, now: Date) -> Bool {
            guard let current else {
                return now.timeIntervalSince(at) < CockpitLimitSwitch.unreadableQuotaCooldown
            }
            return current <= remaining ?? 0
        }
    }

    /// The account each limited session was handled on in its current episode.
    static var handled: [SessionID: AccountID] = [:]
    /// Sessions already told once in this episode that no target can start them: a silent pass every
    /// 30 s is no answer to the user.
    static var startabilityNoticed: [SessionID: AccountID] = [:]

    /// A limited worker without a target, since when, and when it was last decided.
    struct Undecided: Equatable {
        let account: AccountID
        let since: Date
        var at: Date
    }

    /// Workers whose group still has a member without proof that it cannot take them (an old or missing
    /// reading, its session limit, an unreadable catalog or key store): their episode stays open and they
    /// are decided again on fresh data after `undecidedRetry`, never moved across providers meanwhile.
    static var undecided: [SessionID: Undecided] = [:]
    /// Above the five-minute `/usage` cadence's gap; each pass re-reads every Claude sign-in and catalog.
    static let undecidedRetry: TimeInterval = 120
    /// Ceiling of those re-reads: after 30 minutes (about 15 passes) without proof the episode ends as
    /// before, the notice already given stays; a new limit episode decides afresh.
    static let undecidedLimit: TimeInterval = 30 * 60
    static var moves: [SessionID: Move] = [:]
    /// Reported workers an automatic switch left on their account: the log names each skip once.
    static var leftFinished: Set<SessionID> = []
    /// Accounts a session left by an applied switch.
    static var left: [SessionID: [AccountID: Departure]] = [:]
    /// Longer than the 90 s native snapshot window plus one cycle, so a resumed goal is seen first.
    static let escalationDelay: TimeInterval = 150
    /// An account whose quota cannot be read (API key, stale reading) cannot show its change.
    nonisolated static let unreadableQuotaCooldown: TimeInterval = 30 * 60

    /// True the first time an episode learns that nothing can start its session.
    static func notifiesStartability(_ session: SessionID, account: AccountID) -> Bool {
        guard startabilityNoticed[session] != account else { return false }
        startabilityNoticed[session] = account
        return true
    }

    /// True for the first sighting of a session limited on `account`; every later sighting of the
    /// same episode is false, whether the switch worked or not.
    static func begin(_ session: SessionID, account: AccountID) -> Bool {
        guard handled[session] != account else { return false }
        handled[session] = account
        return true
    }

    static func isNewEpisode(_ session: SessionID, account: AccountID, now: Date = Date()) -> Bool {
        handled[session] != account
            && !(undecided[session].map { $0.account == account && now.timeIntervalSince($0.at) < undecidedRetry }
                ?? false)
    }

    /// A limited session no account takes: the notice comes once per episode (`notifies`), and an undecided
    /// group keeps the episode open (`holds`) for at most `undecidedLimit`.
    static func gap(
        _ session: SessionID, account: AccountID, undecided isUndecided: Bool, now: Date = Date(),
    ) -> (notifies: Bool, holds: Bool) {
        let entry = undecided[session].flatMap { $0.account == account ? $0 : nil }
        let holds = isUndecided && (entry.map { now.timeIntervalSince($0.since) < undecidedLimit } ?? true)
        if holds {
            undecided[session] = .init(account: account, since: entry?.since ?? now, at: now)
        }
        return (entry == nil, holds)
    }

    /// An applied switch carries its episode to the target. A native goal keeps `usageLimited`
    /// across accounts until it resumes, so the target would otherwise count as a new episode at
    /// once and the session would move between accounts every pass without a turn (19.10.,
    /// 4FDFDBC2/8CB17325 Caeli <-> Voss). The source stays out of this session's targets.
    static func carry(
        _ session: SessionID, from source: AccountID, remaining: Double?, to target: AccountID, at now: Date = Date(),
    ) {
        handled[session] = target
        failureNotices[session] = nil
        moves[session] = .init(account: target, at: now)
        if source != target {
            left[session, default: [:]][source] = .init(remaining: remaining, at: now)
        }
        left[session]?.removeValue(forKey: target)
    }

    /// The accounts this session must not move back to: each one it left stays excluded until its
    /// remaining quota reads higher than when the session left it (reset or top-up; an unknown
    /// reading then counts as none left). Without a readable quota it returns after a cooldown.
    static func excluded(
        _ session: SessionID, remaining: (AccountID) -> Double?, now: Date = Date(),
    ) -> Set<AccountID> {
        let kept = (left[session] ?? [:]).filter { account, departure in
            departure.holds(current: remaining(account), now: now)
        }
        left[session] = kept.isEmpty ? nil : kept
        return Set(kept.keys)
    }

    /// True once when a session is still limited on the account a switch moved it to, after the
    /// switch had time to settle: the switch did not clear the limit, so the user hears of it
    /// instead of the session moving on again.
    static func escalates(_ session: SessionID, account: AccountID, now: Date = Date()) -> Bool {
        guard let move = moves[session], move.account == account, handled[session] == account,
              now.timeIntervalSince(move.at) >= escalationDelay else { return false }
        moves[session] = nil
        return true
    }

    /// An applied switch carries its episode to the target. A native goal keeps `usageLimited`
    /// across accounts until it resumes, so the target would otherwise count as a new episode at
    /// once and the session would move on every pass without ever running a turn.
    static func carry(_ session: SessionID, to account: AccountID) {
        handled[session] = account
    }

    /// An episode ends once its session is no longer limited on the account it was handled on.
    /// A session whose state is not known yet (restoring after the switch) keeps its episode.
    static func endEpisodes(
        limited: [SessionID: AccountID], unsettled: Set<SessionID> = [], live: Set<SessionID>? = nil,
    ) {
        handled = handled.filter { unsettled.contains($0.key) || limited[$0.key] == $0.value }
        moves = moves.filter { handled[$0.key] == $0.value.account }
        undecided = undecided.filter { unsettled.contains($0.key) || limited[$0.key] == $0.value.account }
        startabilityNoticed = startabilityNoticed.filter { unsettled.contains($0.key) || limited[$0.key] == $0.value }
        if let live {
            left = left.filter { live.contains($0.key) }
            failureNotices = failureNotices.filter { live.contains($0.key) }
            leftFinished.formIntersection(live)
        }
    }

    /// A session held by its account's confirmed work reserve is limited by a fresh reading, not by
    /// a goal that kept its old status: a carried episode does not keep it from the next account.
    static func reopen(_ sessions: Set<SessionID>) {
        for session in sessions where moves[session] != nil {
            handled[session] = nil
            moves[session] = nil
        }
    }

    /// A limited status is the account's limit unless the native error above the composer is the
    /// model's capacity: the capacity retry owns that, and another account would meet the same model.
    nonisolated static func isAccountLimit(screen: String?) -> Bool {
        !(screen.map(CodexModelCapacityError.isCurrent) ?? false)
    }

    /// The same model on another account first (same provider before another, more quota first),
    /// otherwise the coordinator's runtime, which the source account may also carry. DeepSeek only
    /// takes over DeepSeek work; an account with unconfirmed quota ranks after every confirmed one.
    /// Accounts the session just left (`excluding`) are never a target.
    nonisolated static func target(
        sourceProvider: String, sourceAccountID: AccountID, model: String, effort: String?,
        candidates: [NewSessionTaskRequest.Candidate], remaining: [AccountID: Double], coordinator: Runtime?,
        excluding: Set<AccountID> = [], canStart: (Choice) -> Bool = { _ in true },
    ) -> Choice? {
        let deepSeek = WorkerProvider.deepseek.rawValue
        let admitted = candidates.filter {
            ($0.provider != deepSeek || sourceProvider == deepSeek) && !excluding.contains($0.accountID)
        }
        // The source account cannot carry the limited model on, but a different model it still
        // offers (e.g. Claude's per-model weekly quota) is independently admitted there.
        let usable = admitted.filter { $0.accountID != sourceAccountID }
        func ranked(_ list: [NewSessionTaskRequest.Candidate]) -> [NewSessionTaskRequest.Candidate] {
            list.sorted { lhs, rhs in
                let lhsSame = lhs.provider == sourceProvider
                let rhsSame = rhs.provider == sourceProvider
                if lhsSame != rhsSame {
                    return lhsSame
                }
                return (remaining[lhs.accountID] ?? -1) > (remaining[rhs.accountID] ?? -1)
            }
        }
        if let choice = choose(ranked(usable), model: model, efforts: [effort], canStart: canStart) {
            return choice
        }
        guard let coordinator else { return nil }
        let fallback = coordinator.model == model ? usable : admitted
        return choose(
            ranked(fallback.filter { $0.provider == coordinator.provider }), model: coordinator.model,
            efforts: [effort, coordinator.effort], canStart: canStart,
        )
    }

    /// The first candidate offering `model`, with the first preferred effort it supports.
    private nonisolated static func choose(
        _ candidates: [NewSessionTaskRequest.Candidate], model: String, efforts preferred: [String?],
        canStart: (Choice) -> Bool = { _ in true },
    ) -> Choice? {
        for candidate in candidates {
            guard let offered = candidate.models.first(where: { $0.id == model }) else { continue }
            let effort = preferred.compactMap(\.self).first(where: offered.efforts.contains)
                ?? (offered.efforts.contains("medium") ? "medium" : offered.efforts.first)
            guard let effort else { continue }
            let choice = Choice(
                provider: candidate.provider, accountID: candidate.accountID, alias: candidate.alias,
                model: model, effort: effort,
            )
            // Only a target that can really start is chosen; the next candidate gets its turn.
            guard canStart(choice) else { continue }
            return choice
        }
        return nil
    }
}
