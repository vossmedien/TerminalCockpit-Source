import CoreDomain
import Foundation
import SessionFeature

/// Sessions whose account switch runs under their sleep record right now: only this step may switch a
/// sleeping original, and it moves the record with it. `pending` survives a crash between the two
/// writes, so the next wake finishes the rebind instead of leaving the tile asleep for good.
@MainActor
enum CockpitSleepRebind {
    static var inFlight = Set<SessionID>()
    /// Sessions told once in this episode that no other account could take them.
    static var noticed = Set<SessionID>()
    static let pendingKey = "cockpit.sleep-rebind.pending"

    /// A confirmed Codex sleep whose backend ended can take a config-only switch; a retained shared
    /// backend or an unknown outcome cannot prove the original is gone and stays where it is.
    nonisolated static func admits(_ record: SessionSleepRecord?, unreadable: Bool, isClaude: Bool) -> Bool {
        guard let record, !unreadable, !isClaude else { return false }
        return record.phase == .sleeping && record.isResumable && record.backend == .ended
    }

    /// A wake switches first only for an admitted sleep on an account at its limit, reserve or group
    /// threshold; a sleep on an account with quota wakes where it is.
    nonisolated static func wakeSwitches(
        _ record: SessionSleepRecord?, unreadable: Bool, isClaude: Bool, sourceDue: Bool,
    ) -> Bool {
        sourceDue && admits(record, unreadable: unreadable, isClaude: isClaude)
    }

    /// Only a Codex account switch keeps thread and history store; anything else would start a
    /// provider handoff on a sleeping tile.
    nonisolated static func admitsTarget(_ choice: CockpitLimitSwitch.Choice, source: AccountID) -> Bool {
        admitsTarget(provider: choice.provider, account: choice.accountID, source: source)
    }

    nonisolated static func admitsTarget(provider: String, account: AccountID, source: AccountID) -> Bool {
        provider == WorkerProvider.codex.rawValue && account != source
    }

    static func pending(_ defaults: UserDefaults = .cockpit) -> [String: String] {
        defaults.dictionary(forKey: pendingKey) as? [String: String] ?? [:]
    }

    static func setPending(_ id: SessionID, target: AccountID?, _ defaults: UserDefaults = .cockpit) {
        var entries = pending(defaults)
        entries[id.rawValue.uuidString] = target?.rawValue.uuidString
        defaults.set(entries, forKey: pendingKey)
    }
}

extension CockpitRootView {
    /// A wake on an account at its limit or threshold would only resume onto a quota that cannot carry
    /// the next turn, while a switch under the sleep was refused (06c07bf1): the tile hung for good.
    /// The switch and the record rebind come first, so the wake then runs on the target (19.10.2026).
    func sleepWakeNeedsAccountSwitch(_ session: WorkspaceSession) -> Bool {
        let resources = CockpitResourceComposition.shared
        return CockpitSleepRebind.wakeSwitches(
            resources.sleeps[session.id], unreadable: resources.unreadableSleepIDs.contains(session.id),
            isClaude: session.isClaudeSession, sourceDue: groupSourceIsDue(session.accountID),
        )
    }

    /// Switches a sleeping original to the next Codex account with quota, then rebinds its sleep record
    /// to the switched configuration right after; thread, history store, Goal and completed turn stay
    /// the original's. The two writes are separate: a durable marker lets the next wake finish a rebind
    /// a crash interrupted. False when nothing switched; the record is then unchanged.
    func switchSleepingSessionForQuota(_ session: WorkspaceSession) async -> Bool {
        let resources = CockpitResourceComposition.shared
        guard sleepWakeNeedsAccountSwitch(session), let record = resources.sleeps[session.id],
              !CockpitSleepRebind.inFlight.contains(session.id) else { return false }
        await refreshFallbackGroupCatalogs(sources: [session.accountID])
        // Only targets the sleep can take enter the choice, so a group member it cannot take (a Claude account)
        // passes on to the next Codex member instead of ending the attempt.
        let candidates = await limitSwitchCandidates().filter {
            CockpitSleepRebind.admitsTarget(provider: $0.provider, account: $0.accountID, source: session.accountID)
        }
        guard let current = workspaceSessions.first(where: { $0.id == session.id }),
              RuntimeSwitchSourceBinding(current) == RuntimeSwitchSourceBinding(session),
              resources.sleeps[session.id] == record, !CockpitSleepRebind.inFlight.contains(session.id),
              // At the group's early threshold the sleep stays in its own group; links need the reserve.
              let choice = limitSwitchChoice(
                  for: session, candidates: candidates, followsLinks: sourceQuotaIsExhausted(session.accountID),
              ),
              CockpitSleepRebind.admitsTarget(choice, source: session.accountID) else {
            if CockpitSleepRebind.noticed.insert(session.id).inserted {
                postLimitSwitchNotice(session, failure: String(
                    localized: "Schläft auf erschöpftem Konto; kein anderes Codex-Konto verfügbar.", bundle: .main,
                ), offersSwitch: false)
            }
            return false
        }
        // The bypass covers exactly this switch; other switch paths of this session stay held.
        CockpitSleepRebind.inFlight.insert(session.id)
        CockpitSleepRebind.setPending(session.id, target: choice.accountID)
        let applied = await applyLimitSwitch(session, choice: choice)
        CockpitSleepRebind.inFlight.remove(session.id)
        guard applied, let switched = workspaceSessions.first(where: { $0.id == session.id }),
              switched.accountID == choice.accountID else {
            CockpitSleepRebind.setPending(session.id, target: nil)
            return false
        }
        CockpitSleepRebind.noticed.remove(session.id)
        return await finishSleepRebind(switched)
    }

    /// Moves the sleep record to the switched configuration. Also run by a wake after a crash left the
    /// marker: the record still names the source, the session already the marked target.
    func finishSleepRebind(_ session: WorkspaceSession) async -> Bool {
        let resources = CockpitResourceComposition.shared
        guard CockpitSleepRebind.pending()[session.id.rawValue.uuidString] == session.accountID.rawValue.uuidString
        else { return false }
        do {
            guard let record = resources.sleeps[session.id], let reference = session.persistedReference,
                  record.anchor.reference.permissions == reference.permissions,
                  let rebound = record.rebound(to: reference) else { throw CockpitResourceControlError.bindingChanged }
            if !record.anchor.matches(reference, provider: "codex") {
                try await resources.persistSleep(rebound)
            }
            CockpitSleepRebind.setPending(session.id, target: nil)
            return true
        } catch {
            // The switch took effect; an unconfirmed record stays protected and visible, never resumed blindly.
            CockpitResourceSleepLog.failure(session.id, stage: "sleep-rebind", error)
            postLimitSwitchNotice(session, failure: String(
                localized: "Konto gewechselt, Schlafeintrag nicht bestätigt umgebunden; Original prüfen.",
                bundle: .main,
            ), offersSwitch: false)
            return false
        }
    }
}
