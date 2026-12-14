import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// Each limited running session switches once per episode through the one bulk runtime path, so
    /// every direction (Codex and Claude accounts, either provider) keeps goal and history the way a
    /// manual switch does. Sources of an explicit fallback group stay with that group's policy.
    func runLimitSwitchCycle() async {
        guard isPrimaryWindow, didBootstrapWorkspace, !recoveryDecisionGate.holdsAutomaticWork,
              !CockpitClaudeMigration.isRunning, CockpitGlobalStopPolicy.shared.workPermit() != nil else { return }
        let reserve = CockpitAccountWorkReserve.shared
        reserve.pausedAtReserve = reserve.pausedAtReserve.filter { id in
            workspaceSessions.first { $0.id == id }.map { reserve.blocked[$0.accountID] != nil } ?? false
        }
        await CockpitSupersededGuard.shared.refresh()
        let (subjects, unsettled, reserveHeld) = limitSwitchSubjects()
        CockpitLimitSwitch.endEpisodes(
            limited: Dictionary(subjects.map { ($0.id, $0.accountID) }) { first, _ in first }, unsettled: unsettled,
            live: Set(workspaceSessions.map(\.id)),
        )
        CockpitLimitSwitch.reopen(reserveHeld)
        CockpitLimitSwitchBackoff.forget(except: Set(allWorkspaceSessions.map(\.id)))
        CockpitLimitSwitch.settleFailureNotices(remaining: fallbackRemaining)
        for session in subjects where CockpitLimitSwitch.escalates(session.id, account: session.accountID) {
            postLimitSwitchNotice(session, failure: String(
                localized: "Nächster Schritt: Limit-Reset abwarten oder über „Modell/Anbieter wechseln …“ wechseln.",
                bundle: .main,
            ), offersSwitch: false)
        }
        let pending = await limitSwitchPending(subjects)
        guard !pending.isEmpty else { return }
        await refreshFallbackGroupCatalogs(sources: Set(pending.map(\.accountID)))
        let candidates = await limitSwitchCandidates()
        for session in pending where !Task.isCancelled {
            guard let current = workspaceSessions.first(where: { $0.id == session.id }),
                  CockpitLimitSwitch.begin(current.id, account: current.accountID) else { continue }
            // An OpenCode tile decides within its own provider: its accounts join the one candidate
            // list only here, so no other source ever gains an OpenCode target.
            let own = await limitSwitchCandidates(for: current, base: candidates)
            if await !switchLimitedSession(current, candidates: own),
               CockpitLimitSwitch.handled[current.id] == current.accountID {
                CockpitLimitSwitch.handled[current.id] = nil
            }
        }
    }

    /// Open or running sessions held by a usage limit, or still working (or paused by the Cockpit)
    /// on an account whose work reserve is confirmed reached. A session the user paused or stopped
    /// is never limited here: a paused goal is not a limit, a stopped one has no running work, and a
    /// replaced delegation is never continued (TC#244, `CockpitSupersededGuard`).
    /// Sessions whose state is not known yet are returned apart: they neither switch nor end an episode.
    /// Over an explicit list and, in a test, an injected status per session, so the pass's own verdict
    /// can be proven without a live CLI.
    func limitSwitchSubjects(
        in candidates: [WorkspaceSession], statuses injected: [SessionID: SessionStatus]? = nil,
        usageSettled: Bool? = nil,
    ) -> (
        subjects: [WorkspaceSession],
        unsettled: Set<SessionID>,
        reserveHeld: Set<SessionID>,
    ) {
        let reserve = CockpitAccountWorkReserve.shared, settled = usageSettled ?? reserve.usageSettled
        let explicit = Set(accountFallbackPolicies().map(\.sourceAccountID))
        // A group member's reserve belongs to its group; only a usage limit (e.g. one model's own
        // week) is handled here, and then within the group's order.
        let grouped = Set(CockpitAccountFallbackGroups.load().filter(\.enabled).flatMap(\.accountIDs))
        // One pass over the workspace; `sessionStatus(for:)` per session walked all of it again
        // for every session (n² status reads every 30 s, ~12 % of the main thread with 50 tiles).
        let statuses = injected ?? sessionPresentationFacts().statuses
        var unsettled: Set<SessionID> = [], reserveHeld: Set<SessionID> = []
        let subjects = candidates.filter { session in
            guard !explicit.contains(session.accountID) || limitSwitchSubscriptionBlocked(session), // TC#165
                  !CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID)
            else { return false }
            // A stopped or sleeping session is never started by a limit switch; its account is chosen
            // at the next real wake. A session that is starting into its limit keeps its process, so the
            // switch interrupts that start instead of leaving it on the exhausted account.
            let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
            guard CockpitLimitSwitch.movesSession(
                running: lifecycle?.isRunning == true, starting: lifecycle?.state == .starting,
            ) else { return false }
            let status = statuses[session.id] ?? sessionStatus(for: session)
            // Before the first usage reading a reattached tile's old limit screen is no verdict (AC-S1, 1807).
            if !settled || [.checking, .unavailable, .resourceWaiting, .resourceUnknown].contains(status) {
                unsettled.insert(session.id)
            }
            guard settled else { return false }
            if status == .limited || limitSwitchCreditStranded(session) || limitSwitchSubscriptionBlocked(session)
                || limitSwitchStrandedWorker(session, status: status) {
                return CockpitLimitSwitch.isAccountLimit(screen: codexScreen(session))
                    && limitSwitchOwesWork(session, status: status)
            }
            guard !grouped.contains(session.accountID), reserve.blocked[session.accountID] != nil,
                  let limit = reserve.reserves[session.accountID],
                  CockpitAccountWorkReserve.requiresWorkProtection(
                      usageController.state(for: session.accountID), reserve: limit,
                  ) else { return false }
            guard status.isBusy || reserve.pausedAtReserve.contains(session.id) else { return false }
            reserveHeld.insert(session.id)
            return true
        }
        // TC#244: a replaced delegation never switches on; only a tile the pass would move tells its lead.
        return (subjects.filter { supersededRefusal($0) == nil }, unsettled, reserveHeld)
    }

    /// A note, relay or answer the tile has not taken yet.
    func limitSwitchInputWaiting(_ id: SessionID) -> Bool {
        !(CockpitWorkerLinks.shared.queuedInputs[id] ?? []).isEmpty
            || NativeInstructionJournal.shared.waitingRecords().contains { $0.receipt.target.sessionID == id }
    }

    private func switchLimitedSession(
        _ session: WorkspaceSession, candidates: [NewSessionTaskRequest.Candidate],
    ) async -> Bool {
        if terminalLimitNeedsOffer(session) {
            await postLimitSwitchOffer(.init(
                kind: .limitSwitch, title: String(localized: "\(session.project): Limit erreicht", bundle: .main),
                body: String(localized: "\(session.session) meldet ein Kontingentlimit im Terminal.", bundle: .main),
            ), for: session)
            return true
        }
        let decision = limitSwitchDecision(for: session, candidates: candidates)
        // The account's own next startable route (free → Go, same provider family) comes first and is
        // admitted by the same startability rule; a second account only follows when it is not.
        if let own = openCodeSameAccountRoute(session), limitSwitchCanStart(own, session: session) {
            return await applyLimitSwitch(session, choice: own)
        }
        guard let choice = decision.choice else {
            // Not yet proven exhausted: the episode stays open and a later pass decides on fresh data.
            let gap = CockpitLimitSwitch.gap(session.id, account: session.accountID, undecided: decision.undecided)
            if gap.notifies {
                let reason = subscriptionSwitchFailure(session, reason: decision.gapReason ?? String(
                    localized: decision.inGroup ? "Kein anderes Konto der Wechselgruppe ist verfügbar."
                        : "Kein anderes Konto oder Modell ist verfügbar.", bundle: .main,
                ))
                postLimitSwitchNotice(session, failure: limitSwitchWithQuotaWait(session.accountID, reason))
                notifyOwnerOfQuotaWait(session, reason: limitSwitchWithQuotaWait(session.accountID, reason))
            }
            return !gap.holds
        }
        return await applyLimitSwitch(session, choice: choice)
    }

    /// A newly recognized terminal error adds an offer, not a new automatic policy.
    /// Existing native-goal and confirmed-reserve failover remains unchanged.
    func terminalLimitNeedsOffer(_ session: WorkspaceSession) -> Bool {
        guard !session.isClaudeSession, let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              CodexScreenActivity.shared.isUsageLimited(session.id, lifecycle: lifecycle) else { return false }
        return !Self.isLimitedGoal(currentGoalStatus(of: session)) && !sourceQuotaIsExhausted(session.accountID)
    }

    /// The same selection for automatic switches and their explicit retry offer.
    func limitSwitchChoice(
        for session: WorkspaceSession, candidates: [NewSessionTaskRequest.Candidate], followsLinks: Bool = true,
    ) -> CockpitLimitSwitch.Choice? {
        limitSwitchDecision(for: session, candidates: candidates, followsLinks: followsLinks).choice
    }

    /// The choice with what its absence means, from the one group and exhaustion verdict it was made on.
    /// `followsLinks`: at the hard limit or reserve; an early (threshold) switch stays in its own group.
    func limitSwitchDecision(
        for session: WorkspaceSession, candidates: [NewSessionTaskRequest.Candidate], followsLinks: Bool = true,
    ) -> CockpitLimitSwitch.Decision {
        let excluded = limitSwitchExcluded(session)
        guard let group = CockpitAccountFallbackGroups.load().first(where: {
            $0.enabled && $0.accountIDs.contains(session.accountID)
        }) else {
            return ungroupedLimitDecision(for: session, candidates: candidates, excluded: excluded)
        }
        /// A member that can carry the work and whose target the one startability rule admits: a member
        /// with a proven exhausted quota or a pinned model it cannot run passes on to the next one.
        func choice(on member: CockpitAccountFallbackMember) -> CockpitLimitSwitch.Choice? {
            guard !excluded.contains(member.accountID),
                  let target = candidates.first(where: { $0.accountID == member.accountID }),
                  let choice = CockpitLimitSwitch.groupChoice(
                      sourceProvider: limitSwitchProvider(session.accountID), sourceAccountID: session.accountID,
                      model: session.model, effort: session.reasoning.isEmpty ? nil : session.reasoning,
                      override: member.override, target: target, coordinator: limitSwitchCoordinatorRuntime(),
                      defaultModel: groupDefaultModel(member.accountID),
                  ), limitSwitchCanStart(choice, session: session) else { return nil }
            return choice
        }
        let groups = CockpitAccountFallbackGroups.load()
        let member = rankedGroupTarget(
            after: session.accountID, in: groups, followsLinks: followsLinks,
            canTake: { id, owner in owner.members.first { $0.accountID == id }.flatMap(choice(on:)) != nil },
        ).flatMap { choice(on: $0.member) }
        if let member {
            return .init(choice: member, inGroup: true)
        }
        // Across providers only once every other member, linked groups included, provably cannot take it.
        let chain = [group] + (followsLinks ? CockpitAccountFallbackGroups.linkedChain(after: group, in: groups) : [])
        let groupGap = withCreditGap(String(
            localized: "Kein Mitglied der Wechselgruppe kann diesen Wechsel starten (Kontingent, Reserve oder Modell).",
            bundle: .main,
        ), after: session.accountID)
        guard limitSwitchChainCannotCarry(
            chain, for: session, excluded: excluded, candidates: candidates, hardLimit: followsLinks,
        ) else {
            return .init(choice: nil, inGroup: true, undecided: true, gapReason: groupGap)
        }
        guard let cross = crossProviderLimitChoice(for: session, excluding: excluded, candidates: candidates),
              limitSwitchCanStart(cross, session: session) else {
            return .init(choice: nil, inGroup: true, undecided: true, gapReason: groupGap)
        }
        return .init(choice: cross, inGroup: true)
    }

    /// The bulk runtime path for one session, with the reserve-paused goal carried over and one notice.
    /// `authorize` follows the asynchronous switch through to the provider launch boundary.
    /// A revoked authorization or a switch already running defers the attempt (`false`).
    @discardableResult
    func applyLimitSwitch(
        _ session: WorkspaceSession, choice: CockpitLimitSwitch.Choice,
        recordsManualModelChoice: Bool = false,
        transition: CockpitAccountSwitchTransition? = nil,
        early: Bool = false,
        nextCandidate: (@MainActor (_ failure: String) -> String?)? = nil,
        authorize: @escaping @MainActor @Sendable () -> Bool = { true },
        refusal: (@MainActor @Sendable () -> String?)? = nil,
    ) async -> Bool {
        // No automatic switch moves a reported worker that owes nothing (TC#46); the limit pass and the
        // group pass's runtime switch both come through here (the fixed-model Codex transfer of
        // `failOverSessions` does not). The user's own choice and a wake that asks for the session
        // (`switchSleepingSessionForQuota`) still move it.
        guard recordsManualModelChoice || CockpitSleepRebind.inFlight.contains(session.id)
            || !limitSwitchLeavesFinishedWorker(session) else { return false }
        // An automatic switch that failed for this session and target waits (TC#35); the user's own choice
        // never does.
        guard recordsManualModelChoice || limitSwitchBackoffAllows(session, target: choice.accountID) else {
            return false
        }
        let changes = limitSwitchRequest(choice, recordsManualModelChoice: recordsManualModelChoice)
        let reserveGoal = await reservePausedGoal(session)
        let refused = subscriptionRedelivery(session)
        // Everything that must hold before the source is stopped, in one place: migration, the caller's
        // authorization, a user pause, pending lead input and a target that can really start.
        guard (try? requireLimitSwitchBriefDelivery(session)) != nil,
              limitSwitchMayStopSource(session, choice: choice, authorize: authorize) else { return false }
        // An early switch re-checks rest after the reads above: a goal may have started its next turn.
        // Ceiling: a turn starting during the bulk path's own awaits can still be interrupted.
        if early {
            let status = sessionStatus(for: session)
            guard !status.mayBeBusy, status != .waiting else { return false }
        }
        // An accepted offer records the user's choice; automatic failover keeps this false.
        let receipt = await switchForLimit(
            session, changes: changes, transition: transition, manual: recordsManualModelChoice,
            providerChange: choice.provider != limitSwitchProvider(session.accountID) ? choice : nil,
            authorize: authorize, refusal: refusal,
        )
        guard receipt?.outcome != .cancelled else { return false }
        let log = "limit switch \(session.id.rawValue.uuidString) to \(choice.provider)/\(choice.model)"
        guard receipt?.outcome == .applied else {
            return await settleUnappliedLimitSwitch(
                session, choice: choice, outcome: receipt?.outcome, log: log, early: early,
                manual: recordsManualModelChoice, nextCandidate: nextCandidate, authorize: authorize,
            )
        }
        CockpitOrchestrationLog.logger.notice("\(log, privacy: .public) applied")
        CockpitLeitstand.shared.noteLimitSwitch(session)
        CockpitLimitSwitchBackoff.clear(session.id)
        CockpitLimitSwitch.carry(
            session.id, from: session.accountID, remaining: fallbackRemaining(session.accountID), to: choice.accountID,
        )
        // The episode that this switch answered is over: the same native error stays handled, and the
        // target's own next limit carries a new marker and starts the next switch (review 3).
        CockpitOpenCodeTurnLimit.endEpisode(session)
        CockpitAccountWorkReserve.shared.pausedAtReserve.remove(session.id)
        await continueSwitchedGoal(
            session, choice: choice, reserveGoal: reserveGoal, early: early, authorize: authorize,
        )
        redeliverAfterSubscriptionSwitch(session, choice: choice, refused: refused)
        return true
    }

    func postLimitSwitchNotice(
        _ session: WorkspaceSession, failure reason: String, offersSwitch: Bool = true, early: Bool = false,
    ) {
        let part = CockpitSessionNotices.Part(
            kind: .limitSwitch,
            title: String(localized: "\(session.project): Automatischer Wechsel fehlgeschlagen", bundle: .main),
            body: early
                ? String(localized: "\(session.session) erreicht die Wechselschwelle. \(reason)", bundle: .main)
                : String(localized: "\(session.session) hat das Limit erreicht. \(reason)", bundle: .main),
        )
        if offersSwitch {
            Task { await postLimitSwitchOffer(part, for: session) }
        } else {
            CockpitSessionNotices.post(part, sessionID: session.id)
        }
    }
}
