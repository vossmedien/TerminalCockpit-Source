import CoreDomain
import Foundation
import OrchestrationFeature

/// Which member a group session moves to, and the next one after a failed attempt.
extension CockpitRootView {
    /// The policy's target unless this session's switch already failed there in this episode; then
    /// the next member of the group in its order that can take over.
    func groupTarget(
        for session: WorkspaceSession, policy: CockpitAccountExhaustionFallbackPolicy, early: Bool,
    ) -> CockpitAccountFallbackMember? {
        let groups = CockpitAccountFallbackGroups.load()
        guard CockpitAccountFallbackGroups.group(of: policy.sourceAccountID, in: groups) != nil else {
            return .init(
                accountID: policy.targetAccountID,
                model: policy.model,
                reasoningEffort: policy.reasoningEffort,
            )
        }
        let failed = CockpitGroupSwitchEpisodes.failedTargets[session.id]?[policy.sourceAccountID] ?? []
        if !failed.contains(policy.targetAccountID) {
            return CockpitAccountFallbackGroups.member(
                policy.targetAccountID, reachableFrom: policy.sourceAccountID, in: groups,
            )?.member ?? .init(accountID: policy.targetAccountID)
        }
        return rankedGroupTarget(
            after: policy.sourceAccountID, in: groups, followsLinks: !early,
            canTake: { !failed.contains($0) && groupMemberCanTakeOver($0, in: $1, early: early) },
        )?.member
    }

    /// Rest above the member's own reserve, the measure a group ranks its targets by (TC#48).
    func groupMemberRoom(_ id: AccountID) -> Double? {
        fallbackRemaining(id).map { $0 - Double(fallbackReserve(id)) }
    }

    /// The group target ranked by room, holding the policy's last target (TC#48): a near tie or an aged
    /// reading cannot flip the policy between passes and refuse a switch in flight. Only the policy
    /// (`records`) moves the held target; a session's retry or the limit switch merely reads it.
    func rankedGroupTarget(
        after source: AccountID, in groups: [CockpitAccountFallbackGroup], followsLinks: Bool, records: Bool = false,
        canTake: (AccountID, CockpitAccountFallbackGroup) -> Bool,
    ) -> (member: CockpitAccountFallbackMember, group: CockpitAccountFallbackGroup)? {
        let target = CockpitAccountFallbackGroups.failoverTarget(
            after: source, in: groups, followsLinks: followsLinks, room: groupMemberRoom,
            keep: CockpitGroupSwitchEpisodes.rankedTargets[source], canTake: canTake,
        )
        if records {
            CockpitGroupSwitchEpisodes.rankedTargets[source] = target?.member.accountID
        }
        return target
    }

    /// The switch records its target binding before it starts it: from then on the tile belongs to
    /// exactly that target account, which is no foreign change. Without this, a Claude switch (no
    /// `CockpitAccountSwitchTransition` exists for it) refused itself right after the source stop and
    /// its rollback restarted the source on the old account (2.11.2026, seven leads at 1 %).
    func groupSwitchStillWanted(
        _ current: WorkspaceSession, policy: CockpitAccountExhaustionFallbackPolicy,
        target: AccountID, transition: CockpitAccountSwitchTransition?, permit: CockpitGlobalStopPermit,
    ) -> @MainActor @Sendable () -> Bool {
        let refusal = groupSwitchRefusal(
            current, policy: policy, target: target, transition: transition, permit: permit,
        )
        return { refusal() == nil }
    }

    /// Why the group no longer wants this switch, nil while it does. The switch fails with this reason
    /// (`limitSwitchCheck`), never with an unnamed "Die Eingabe wird nicht mehr gebraucht." (4.11.2026).
    func groupSwitchRefusal(
        _ current: WorkspaceSession, policy: CockpitAccountExhaustionFallbackPolicy,
        target: AccountID, transition: CockpitAccountSwitchTransition?, permit: CockpitGlobalStopPermit,
    ) -> @MainActor @Sendable () -> String? {
        {
            guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else {
                return String(localized: "Ein Stopp hält die automatische Arbeit an.", bundle: .main)
            }
            if let change = groupPolicyChange(policy) {
                return change
            }
            if userPausedGoal(current) {
                return String(localized: "Das Ziel der Session ist vom Nutzer pausiert.", bundle: .main)
            }
            if let transition {
                return accountSwitchIsCurrent(transition)
                    ? nil : String(localized: "Die Kachel wurde inzwischen anders umgestellt.", bundle: .main)
            }
            guard let live = workspaceSessions.first(where: { $0.id == current.id }) else {
                return String(localized: "Die Kachel ist geschlossen.", bundle: .main)
            }
            return live.accountID == policy.sourceAccountID || live.accountID == target
                ? nil : String(localized: "Die Kachel läuft inzwischen auf einem anderen Konto.", bundle: .main)
        }
    }

    /// Why the source's policy no longer holds, nil while it does.
    private func groupPolicyChange(_ policy: CockpitAccountExhaustionFallbackPolicy) -> String? {
        let policies = accountFallbackPolicies()
        guard !policies.contains(policy) else { return nil }
        if let refusal = accountCreditRefusal(policy.targetAccountID) {
            return refusal
        }
        if let now = policies.first(where: { $0.sourceAccountID == policy.sourceAccountID }) {
            let alias = switchAccountAlias(now.targetAccountID)
            return String(localized: "Die Wechselgruppe wählt jetzt \(alias).", bundle: .main)
        }
        guard groupSourceIsDue(policy.sourceAccountID) else {
            let alias = switchAccountAlias(policy.sourceAccountID)
            return String(localized: "\(alias) ist nicht mehr an Limit oder Wechselschwelle.", bundle: .main)
        }
        return String(localized: "Kein Konto der Wechselgruppe kann den Wechsel mehr übernehmen.", bundle: .main)
    }

    /// A gap notice's reason with the members passed over for lack of credit, the one fact there the user can
    /// act on; unchanged where there are none.
    func withCreditGap(_ reason: String, after source: AccountID) -> String {
        groupCreditGap(after: source).map { "\(reason) \($0)" } ?? reason
    }

    /// The members passed over for lack of credit, in the source's group and the groups it links to.
    func groupCreditGap(after source: AccountID) -> String? {
        let groups = CockpitAccountFallbackGroups.load()
        guard let group = CockpitAccountFallbackGroups.group(of: source, in: groups) else { return nil }
        var seen: Set<AccountID> = [source]
        let empty = ([group] + CockpitAccountFallbackGroups.linkedChain(after: group, in: groups))
            .flatMap(\.accountIDs).filter { seen.insert($0).inserted && accountOutOfCredit($0) != nil }
        guard !empty.isEmpty else { return nil }
        let names = empty.map(switchAccountAlias).joined(separator: ", ")
        // Selection and the offer treat these as empty for up to `CockpitAccountCreditRefusals.lifetime`; after a
        // top-up only the user's own switch rechecks them, so the notice says where.
        return String(
            localized: "Ohne Guthaben: \(names). Nach dem Aufladen „Modell/Anbieter wechseln …“ nutzen.", bundle: .main,
        )
    }

    /// An early attempt does not use up the attempt at the hard limit or reserve.
    func reopenEarlyEpisodesAtHardLimit() {
        for id in CockpitGroupSwitchEpisodes.earlyHandled {
            guard let source = CockpitGroupSwitchEpisodes.handled[id] else {
                CockpitGroupSwitchEpisodes.earlyHandled.remove(id)
                continue
            }
            if sourceQuotaIsExhausted(source) {
                CockpitGroupSwitchEpisodes.handled[id] = nil
                CockpitGroupSwitchEpisodes.failedTargets[id] = nil
                CockpitGroupSwitchEpisodes.earlyHandled.remove(id)
            }
        }
    }

    func markGroupHandled(_ id: SessionID, source: AccountID, early: Bool) {
        CockpitGroupSwitchEpisodes.handled[id] = source
        if early {
            CockpitGroupSwitchEpisodes.earlyHandled.insert(id)
        } else {
            CockpitGroupSwitchEpisodes.earlyHandled.remove(id)
        }
    }

    /// A target that refused without effect leaves the session to the next member on the next pass,
    /// whose name the notice gives; any other failure ends the try for this episode.
    func nextGroupCandidate(
        after failure: String, session: WorkspaceSession, policy: CockpitAccountExhaustionFallbackPolicy,
        failed choice: CockpitLimitSwitch.Choice, early: Bool,
    ) -> String? {
        guard SessionAccountTransferError.isEffectFreeTargetRefusal(failure),
              workspaceSessions.first(where: { $0.id == session.id })?.accountID == policy.sourceAccountID
        else { return nil }
        CockpitGroupSwitchEpisodes.failedTargets[session.id, default: [:]][policy.sourceAccountID, default: []]
            .insert(choice.accountID)
        return groupTarget(for: session, policy: policy, early: early).flatMap { member in
            accountController.accounts.first { $0.id == member.accountID }?.alias
                ?? ClaudeAccountsController.shared.account(member.accountID)?.alias
        }
    }

    func groupSwitchPending(_ policy: CockpitAccountExhaustionFallbackPolicy) -> [WorkspaceSession] {
        workspaceSessions.filter {
            $0.accountID == policy.sourceAccountID
                && CockpitGroupSwitchEpisodes.handled[$0.id] != policy.sourceAccountID
                && !CockpitScopeStopLatch.shared.blocks(session: $0.id, project: $0.projectID)
                && (workspaceTiles.isVisible($0.id) || runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true)
                && !Self.groupSwitchHolds($0.id)
        }
    }

    /// A sleeping session uses no quota and cannot switch under its sleep record (its wake moves it,
    /// `switchSleepingSessionForQuota`), nor one whose start is unsettled or whose rebind runs now.
    /// Ceiling: once it runs on the source account, a later pass moves it.
    static func groupSwitchHolds(_ id: SessionID) -> Bool {
        resourcesHoldRuntimeSwitch(id) || CockpitSleepRebind.inFlight.contains(id)
    }
}

extension CockpitAccountFallbackGroups {
    /// The reserve before the order (TC#48): within the group the order-based choice lands in, the
    /// member with the most `room` (rest above its own reserve) takes over. The order breaks only a
    /// tie; a member without a fresh reading ranks behind every member with one. `keep`, the target
    /// chosen before, stays while it can take over and is at most `keepMargin` points behind the best.
    static func failoverTarget(
        after source: AccountID, in groups: [CockpitAccountFallbackGroup], followsLinks: Bool,
        room: (AccountID) -> Double?, keep: AccountID? = nil,
        canTake: (AccountID, CockpitAccountFallbackGroup) -> Bool,
    ) -> (member: CockpitAccountFallbackMember, group: CockpitAccountFallbackGroup)? {
        guard let first = failoverTarget(after: source, in: groups, followsLinks: followsLinks, canTake: canTake)
        else { return nil }
        let members = first.group.members
        let start = members.firstIndex { $0.accountID == source }.map { $0 + 1 } ?? 0
        let ordered = (members[start...] + members[..<start]).filter {
            $0.accountID != source && canTake($0.accountID, first.group)
        }
        let best = ordered.enumerated().max { lhs, rhs in
            let (left, right) = (room(lhs.element.accountID) ?? -.infinity, room(rhs.element.accountID) ?? -.infinity)
            return left == right ? lhs.offset > rhs.offset : left < right
        }
        if let kept = ordered.first(where: { $0.accountID == keep }), let best,
           room(kept.accountID).map({ $0 >= (room(best.element.accountID) ?? 0) - keepMargin }) ?? true {
            return (kept, first.group)
        }
        return (best?.element ?? first.member, first.group)
    }

    static let keepMargin = 10.0
}
