import CockpitInboxFeature
import CoreDomain
import Foundation

/// Which quota notices need the user (user finding 26.10.2026, "diverse Kontingentfehler"): a switch that
/// applied, an early attempt at the group threshold that left the session in place (the hard limit tries
/// again) and a failure with a next candidate settle themselves and stay in the log; no account left at the
/// limit, an early failure that may have stopped the session, a goal that did not carry on and a failed manual
/// switch remain banners.
enum CockpitQuotaNotices {
    /// `inPlace`: the session provably still runs on its account, or the target refused without effect. A
    /// stopped session never reaches the hard limit that would retry it, so its work would lie idle unseen.
    static func needsUser(applied: Bool, early: Bool, inPlace: Bool = true, retries: Bool) -> Bool {
        !applied && !(early && inPlace) && !retries
    }
}

extension CockpitLimitSwitch {
    /// The account each session's failed automatic switch was reported on, with its quota then.
    static var failureNotices: [SessionID: (account: AccountID, departure: Departure)] = [:]

    /// A failed automatic switch is reported once per limit stretch on its account. The stretch outlives
    /// `handled`: a Claude lead's status leaves `limited` whenever its workers, a goal resume or a
    /// recovery restart run (27.10.2026: bmos and ~40 tiles were told every few minutes). It ends when
    /// the account's quota reads higher (`settleFailureNotices` each pass), an applied switch moves the
    /// session (`carry`) or the session closes.
    static func notifiesFailure(
        _ session: SessionID, account: AccountID, remaining: Double?, now: Date = Date(),
    ) -> Bool {
        if let notice = failureNotices[session], notice.account == account,
           notice.departure.holds(current: remaining, now: now) {
            return false
        }
        failureNotices[session] = (account, .init(remaining: remaining, at: now))
        return true
    }

    /// Every limit pass forgets the notices whose account recovered since (reset, top-up, or the
    /// cooldown of an unreadable quota), so a later exhaustion is reported again.
    static func settleFailureNotices(remaining: (AccountID) -> Double?, now: Date = Date()) {
        failureNotices = failureNotices.filter { _, notice in
            notice.departure.holds(current: remaining(notice.account), now: now)
        }
    }

    /// A limit switch's choice and, without one, whether the session's group is still undecided: some other
    /// member is not yet proven unable (`groupIsExhausted`) for a session that may cross providers, so its
    /// episode stays open instead of ending in a notice.
    struct Decision: Equatable {
        var choice: Choice?
        var inGroup = false
        var undecided = false
        /// Why no target was chosen, for the one notice of this episode.
        var gapReason: String?
    }
}

/// What a finished automatic switch tells the user, and how the goal carries on at the target.
extension CockpitRootView {
    /// One notice with the reason when the user has to act (`CockpitQuotaNotices`); a target refusal
    /// without effect moves on to the next candidate when there is one (`isEffectFreeTargetRefusal`
    /// decides; any possible effect never moves on).
    func reportLimitSwitchFailure(
        _ session: WorkspaceSession, choice _: CockpitLimitSwitch.Choice, outcome: BulkRuntimeControlReceipt.Outcome?,
        log: String, early: Bool, nextCandidate: (@MainActor (_ failure: String) -> String?)?, manual: Bool = false,
    ) {
        let reason = switch outcome {
        case let .failed(message)?, let .unconfirmed(message)?: message
        default: String(localized: "Wechsel nicht ausgeführt.", bundle: .main)
        }
        CockpitOrchestrationLog.logger.notice("\(log, privacy: .public) failed: \(reason, privacy: .public)")
        let next = nextCandidate?(reason)
        let inPlace = SessionAccountTransferError.isEffectFreeTargetRefusal(reason)
            || (runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
                && workspaceSessions.first { $0.id == session.id }?.accountID == session.accountID)
        guard CockpitQuotaNotices.needsUser(applied: false, early: early, inPlace: inPlace, retries: next != nil) else {
            let then = next.map { "next \($0)" } ?? "hard limit retries"
            CockpitOrchestrationLog.logger.notice("\(log, privacy: .public) no notice: \(then, privacy: .public)")
            return
        }
        // An accepted offer is the user's own attempt: its failure always answers it.
        guard manual || CockpitLimitSwitch.notifiesFailure(
            session.id, account: session.accountID, remaining: fallbackRemaining(session.accountID),
        ) else {
            CockpitOrchestrationLog.logger.notice("\(log, privacy: .public) no notice: already reported")
            return
        }
        postLimitSwitchNotice(session, failure: reason, early: early)
    }

    /// A group with no target: a banner at the hard limit; an early attempt only goes to the log, since
    /// the hard limit tries again.
    func reportGroupSwitchGap(_ session: WorkspaceSession, failure: String, early: Bool) {
        guard CockpitQuotaNotices.needsUser(applied: false, early: early, retries: false) else {
            let line = "group switch \(session.id.rawValue.uuidString) early, no notice: \(failure)"
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
            return
        }
        postLimitSwitchNotice(session, failure: failure, early: early)
    }

    /// The goal carries on at the new account: a reserve-paused one resumes, a limit-held one is queued.
    func continueSwitchedGoal(
        _ session: WorkspaceSession, choice: CockpitLimitSwitch.Choice, reserveGoal: ReservePausedGoal?, early: Bool,
        authorize: @escaping @MainActor @Sendable () -> Bool,
    ) async {
        // Called once the switch applied, before the goal resumes: both account cards name it.
        AccountSwitchHistory.record(
            from: session.accountID, alias: session.account, to: choice.accountID, alias: choice.alias,
        )
        if let reserveGoal, await !resumeReservePausedGoal(reserveGoal, on: session.id, authorize: authorize) {
            postLimitSwitchNotice(session, failure: String(
                localized: "Gewechselt, aber das pausierte Ziel ist am neuen Konto nicht wieder aktiv.", bundle: .main,
            ), offersSwitch: false)
            return
        }
        if reserveGoal == nil, await !resumeUsageLimitedGoal(session.id) {
            postLimitSwitchNotice(session, failure: String(
                localized: "Gewechselt, aber das am Limit angehaltene Ziel ist am neuen Konto nicht eingereiht.",
                bundle: .main,
            ), offersSwitch: false, early: early)
            return
        }
        noteLimitSwitchApplied(session, choice: choice, early: early)
    }

    /// An applied switch needs nothing from the user: the log and the account cards' switch history keep it.
    func noteLimitSwitchApplied(_ session: WorkspaceSession, choice: CockpitLimitSwitch.Choice, early: Bool) {
        let line = "limit switch \(session.id.rawValue.uuidString) applied (early \(early)) on "
            + "\(choice.alias) \(choice.model), no notice"
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
    }
}

extension CockpitRootView {
    /// Automatic failover stays unpinned; an accepted offer retains the user's selected runtime.
    func limitSwitchRequest(
        _ choice: CockpitLimitSwitch.Choice, recordsManualModelChoice: Bool = false,
    ) -> BulkRuntimeControlRequest {
        let deepSeek = Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
        return .init(
            provider: RuntimeProviderCatalog.provider(of: choice.accountID, deepSeekAccountIDs: deepSeek),
            accountID: choice.accountID, model: choice.model, reasoningEffort: choice.effort,
            recordsManualModelChoice: recordsManualModelChoice,
        )
    }

    /// The reason is recorded with the tile's earlier binding; `cockpit_delegation_status` names it. An
    /// automatic move to another provider names its target there: it needs no notice of its own.
    func switchForLimit(
        _ session: WorkspaceSession, changes: BulkRuntimeControlRequest, transition: CockpitAccountSwitchTransition?,
        manual: Bool, providerChange target: CockpitLimitSwitch.Choice?,
        authorize: @escaping @MainActor @Sendable () -> Bool, refusal: (@MainActor @Sendable () -> String?)? = nil,
    ) async -> BulkRuntimeControlReceipt? {
        let reason: String
        if manual {
            reason = String(localized: "Wechsel nach Kontolimit, vom Nutzer gewählt", bundle: .main)
        } else if let target {
            let (alias, model, effort) = (target.alias, target.model, target.effort)
            reason = String(
                localized: "Automatischer Anbieterwechsel nach Kontolimit: weiter auf \(alias) mit \(model)/\(effort)",
                bundle: .main,
            )
        } else {
            reason = String(localized: "Automatischer Wechsel: Nutzungslimit des bisherigen Kontos", bundle: .main)
        }
        // An automatic move onto a Claude API member of the session's group or its linked groups may start it.
        let grant = manual ? nil : changes.accountID.flatMap { target in
            Self.isGroupAPIMember(
                target, of: session.accountID, groups: CockpitAccountFallbackGroups.load(),
                isAPI: { ClaudeAccountsController.shared.account($0)?.isAPI == true },
            ) ? target : nil
        }
        // Only the switch's own Claude start takes it (`switchTileToClaude`), once.
        return await ClaudeAPISessionSupport.$authorizedStart.withValue(grant.map(ClaudeAPIStartToken.init)) {
            await CockpitTilePredecessors.switching([session.id], reason: reason) {
                await switchSessions(
                    [session.id], changes: changes, transition: transition, userInitiated: manual,
                    authorize: limitSwitchCheck(session, authorize: authorize, refusal: refusal), report: { _ in },
                )
            }.first
        }
    }

    /// A target that refused for credit in this attempt: the account-level proof now keeps every path off it, so
    /// the caller's authorization has turned and the failure would go unreported and use up the switch. It is
    /// reported by name, and the switch stays due: the next pass takes the next member (Codex review P2).
    func limitSwitchTargetTurnedEmpty(_ session: WorkspaceSession, choice: CockpitLimitSwitch.Choice) -> Bool {
        choice.accountID != session.accountID && accountOutOfCredit(choice.accountID) != nil
            && workspaceSessions.first { $0.id == session.id }?.accountID == session.accountID
    }

    /// The member the group passes the session to now, named in place of a failure notice.
    func groupTargetAfterCredit(_ session: WorkspaceSession) -> @MainActor (_ failure: String) -> String? {
        { _ in
            accountFallbackPolicies().first { $0.sourceAccountID == session.accountID }
                .map { switchAccountAlias($0.targetAccountID) }
        }
    }

    /// Binding the worker starts its process. Its first brief still belongs to that account and thread
    /// until the native CLI accepts it, including while a submitted or uncertain send is reconciled.
    func requireLimitSwitchBriefDelivery(_ session: WorkspaceSession) throws {
        guard NativeInstructionJournal.shared.records.values.contains(where: { record in
            let receipt = record.receipt
            return receipt.target.sessionID == session.id && receipt.target.accountID == session.accountID
                && receipt.launchState == .bound
                && NativeInstructionReceipt.firstBriefScopes.contains(receipt.authorizationScope ?? "")
                && [.waiting, .sending, .submitted, .unknown].contains(receipt.phase)
        }) else { return }
        let reason = String(localized: "Der Worker wartet auf die Zustellung seines Erstauftrags.", bundle: .main)
        let line = "limit switch \(session.id.rawValue.uuidString) deferred: \(reason)"
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        throw SessionInputNotWanted(reason: reason)
    }

    /// The check the switch repeats up to its acceptance (`CockpitRuntimeSwitchAdapter.check`). A refusal
    /// says why where the caller knows it (`groupSwitchRefusal`); a user pause always does.
    func limitSwitchCheck(
        _ session: WorkspaceSession, authorize: @escaping @MainActor @Sendable () -> Bool,
        refusal: (@MainActor @Sendable () -> String?)?,
    ) -> @MainActor @Sendable () throws -> Void {
        {
            guard authorize() else { throw SessionInputNotWanted(reason: refusal?()) }
            try requireLimitSwitchBriefDelivery(session)
            guard !userPausedGoal(session) else {
                throw SessionInputNotWanted(
                    reason: String(localized: "Das Ziel der Session ist vom Nutzer pausiert.", bundle: .main),
                )
            }
        }
    }

    /// A Claude API account in the enabled switch group that holds the session's account, or in a group
    /// linked after it: the walk the user configured authorizes its automatic start.
    nonisolated static func isGroupAPIMember(
        _ target: AccountID, of source: AccountID, groups: [CockpitAccountFallbackGroup], isAPI: (AccountID) -> Bool,
    ) -> Bool {
        target != source && isAPI(target)
            && CockpitAccountFallbackGroups.member(target, reachableFrom: source, in: groups) != nil
    }
}
