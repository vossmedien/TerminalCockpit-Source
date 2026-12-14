import AccountFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import ModelFeature
import ProjectFeature
import UsageFeature

/// Why no worker of a provider can start now, in words for the session that asked.
struct WorkerUnavailable: LocalizedError, Equatable {
    let reason: String

    var errorDescription: String? {
        reason
    }
}

/// Delegations whose worker could not start: asked again, they are declined with the same reason
/// instead of asking the user once more and creating another empty worktree.
@MainActor
enum CockpitDelegationFailures {
    static var reasons: [String: String] = [:]
    /// Waiting for genuine prerequisites never revokes the original request merely by age.
    static func isStale(_ request: DelegationRequest, now _: Date = Date()) -> Bool {
        reasons[request.id] != nil
    }
}

/// A worker counts as ended only when this run of the Cockpit saw its process stopped for a while:
/// right after an app restart every worker is briefly not running while it resumes, and counting
/// that as a cancel ended the link of a worker that went on working (BetterIPTV, 29.09.).
@MainActor
enum CockpitWorkerLiveness {
    static let grace: TimeInterval = 120
    static var stoppedSince: [SessionID: Date] = [:]

    static func hasStopped(_ worker: SessionID, running: Bool, startedAt: Date, now: Date = Date()) -> Bool {
        guard !running else {
            stoppedSince[worker] = nil
            return false
        }
        let since = stoppedSince[worker] ?? now
        stoppedSince[worker] = since
        return now.timeIntervalSince(since) >= grace && now.timeIntervalSince(startedAt) >= grace
    }

    /// A worker whose tile left the workspace: the same grace decides, so a restart or a relaunch
    /// attempt that is still under way is not cut in its own slot.
    static var tilelessSince: [SessionID: Date] = [:]

    static func hasBeenTileless(_ worker: SessionID, startedAt: Date, now: Date = Date()) -> Bool {
        let since = tilelessSince[worker] ?? now
        tilelessSince[worker] = since
        return now.timeIntervalSince(since) >= grace && now.timeIntervalSince(startedAt) >= grace
    }
}

extension CockpitRootView {
    /// Project, parent and coordinator account intent precedes quota ranking while that account can take
    /// new work (`automaticWorkerAccount`); otherwise the balancer chooses another account of the provider.
    /// Explicit request accounts use selectedWorkerAccount. `minimum` is a task class's admission minimum.
    func workerAccount(
        _ provider: WorkerProvider, preferring parent: WorkspaceSession?, projectID: ProjectID? = nil,
        excluding sessionID: SessionID? = nil, minimum: Int? = nil, among accounts: Set<AccountID>? = nil,
    ) throws -> AccountID {
        // A binding below the class minimum gives way like an exhausted one (projectx ce3d5803, 19.11.2026).
        let intent = automaticWorkerAccount(provider: provider.rawValue, projectID: projectID, parent: parent)
        let (binding, candidates) = CockpitDelegationAccountSelection.admissionCandidates(
            registryAccounts().filter { $0.provider == provider.rawValue && accounts?.contains($0.id) != false },
            id: \.id, binding: intent,
        ) { automaticAccountWorkRefusal($0, excluding: sessionID, minimum: minimum) }
        // Model "" weighs the plan's windows only; the model is chosen from the account's catalog after.
        let (admitted, refusal) = admittedWorkerAccounts(candidates, excluding: sessionID, minimum: minimum)
        let ranked = AccountBalancer.rank(automaticCandidates(admitted), model: "", now: Date())
        // An account without a running worker first; a busy one only when no idle one is admitted (TC#139).
        if let best = idleFirst(ranked) {
            CockpitOrchestrationLog.logger.info(
                "worker account \(provider.rawValue, privacy: .public): \(Self.balanceLog(ranked), privacy: .public)",
            )
            return best.account.id
        }
        if let binding {
            throw WorkerUnavailable(reason: Self.bindingRefusal(provider, binding: binding, refusal: refusal))
        }
        let now = Date()
        if let reason = refusal, admitted.isEmpty {
            throw WorkerUnavailable(reason: reason)
        }
        let open = candidates.filter { !$0.isAPI && ModelAvailability.isAvailable($0, model: "", now: now) }
        let spared = open.filter { ModelAvailability.isAtSwitchThreshold($0, model: "", now: now) }
        if !spared.isEmpty, spared.count == open.count {
            throw WorkerUnavailable(reason: Self.thresholdRefusal(provider, spared: spared, now: now))
        }
        guard provider == .claude else {
            let ofProvider = accountController.accounts.filter { Self.registryProvider($0) == provider }
            throw WorkerUnavailable(reason: unavailableReason(provider, accounts: ofProvider))
        }
        guard !ClaudeAccountsController.shared.accounts.isEmpty else {
            throw WorkerUnavailable(reason: String(
                localized: "Kein Claude-Konto hinzugefügt. Unter Accounts ein Claude-Konto hinzufügen.", bundle: .main,
            ))
        }
        throw WorkerUnavailable(reason: String(
            localized: "Kein Claude-Abokonto hat gerade Kontingent frei; API-Konten starten nur ausdrücklich gewählt.",
            bundle: .main,
        ))
    }

    /// The candidates the start admission takes, and the first refusal among the others.
    private func admittedWorkerAccounts(
        _ candidates: [RegistryAccount], excluding sessionID: SessionID?, minimum: Int?,
    ) -> (admitted: [RegistryAccount], refusal: String?) {
        let refusals = candidates.map { automaticAccountWorkRefusal($0.id, excluding: sessionID, minimum: minimum) }
        return (zip(candidates, refusals).compactMap { $1 == nil ? $0 : nil }, refusals.lazy.compactMap(\.self).first)
    }

    /// The bound account's own refusal, not a bare "not available" (TC#124: a class minimum of 20 % at 3 %
    /// rest read like a broken account). An account the requester names keeps only the user's general
    /// minimum (`readmitForClass`), so the refusal says how to start there anyway.
    nonisolated static func bindingRefusal(_ provider: WorkerProvider, binding: AccountID, refusal: String?) -> String {
        let reason = refusal.map { " (\($0))" } ?? ""
        return "Das gewählte \(provider.title)-Konto \(binding.rawValue.uuidString) ist für einen automatischen "
            + "Start nicht verfügbar\(reason). Es wird kein anderes Konto verwendet; ausdrücklich als account "
            + "genannt, gilt nur das allgemeine Mindestkontingent."
    }

    /// Every usable account is at its failover threshold: say so instead of starting a worker that
    /// would have to switch on its first turn.
    nonisolated static func thresholdRefusal(
        _ provider: WorkerProvider,
        spared: [RegistryAccount],
        now: Date,
    ) -> String {
        let names = spared.map { account in
            let rest = ModelAvailability.remaining(account, model: "", now: now).map { "\(Int($0)) %" } ?? "?"
            return "\(account.alias) \(rest) (Schwelle \(Int(account.switchThresholdPercent)) %)"
        }.joined(separator: ", ")
        return String(
            localized: """
            Alle \(provider.title)-Konten liegen an oder unter ihrer Wechselschwelle: \(names). Kein automatischer \
            Start; Konto ausdrücklich nennen oder Kontingent-Reset abwarten.
            """,
            bundle: .main,
        )
    }

    /// "Caeli expiringSoon 40; Main ample 70" – the order the balance chose from.
    nonisolated static func balanceLog(_ ranked: [AccountBalancer.Ranked]) -> String {
        ranked.prefix(4).map { entry in
            "\(entry.account.alias) \(entry.standing) \(entry.headroom.map { String(Int($0)) } ?? "?")"
        }.joined(separator: "; ")
    }

    private func unavailableReason(_ provider: WorkerProvider, accounts: [ManagedAccountProfile]) -> String {
        guard !accounts.isEmpty else {
            return String(localized: "Kein \(provider.title)-Account ist eingerichtet.", bundle: .main)
        }
        let resets = accounts.compactMap { Self.exhaustedUntil(usageController.state(for: $0.id)) }
        let reserved = accounts.filter {
            CockpitAccountWorkReserve.shared.blocked[$0.id] != nil
                && Self.exhaustedUntil(usageController.state(for: $0.id)) == nil
        }.map(\.alias)
        let base = resets.min().map { reset in
            let time = reset.formatted(.dateTime.day().month(.twoDigits).hour().minute())
            return String(localized: "\(provider.title) ist bis \(time) erschöpft.", bundle: .main)
        } ?? String(localized: "Kein \(provider.title)-Account ist gerade nutzbar.", bundle: .main)
        guard !reserved.isEmpty else { return base }
        // A user rule keeps such an account for its own work (e.g. Caeli); say so, not "none usable".
        let names = reserved.joined(separator: ", ")
        return base + " " + String(
            localized: "\(names) hat noch Kontingent, hält aber seine Arbeitsreserve.", bundle: .main,
        )
    }

    /// When the tightest window of an account resets, if that window is used up.
    /// Subscription accounts only (API billing runs only when named: the first account was an API key
    /// without credit and every automatic Claude worker started there, 17.10.2026), and of them the one
    /// with the most quota left; an exhausted account never wins by position. Unconfirmed quota ranks
    /// below any confirmed rest; the lead's or orchestrator's account breaks ties.
    nonisolated static func claudeWorkerAccount(
        _ accounts: [ClaudeAccount], blocked: Set<AccountID>, preferred: Set<AccountID>,
        remaining: (ClaudeAccount) -> Double?,
    ) -> AccountID? {
        let usable = accounts.filter { account in
            !account.isAPI && !blocked.contains(account.id)
                && remaining(account).map { $0 > Double(account.workReservePercent ?? 0) } ?? true
        }
        return usable.max { lhs, rhs in
            let (left, right) = (remaining(lhs) ?? -1, remaining(rhs) ?? -1)
            return left != right ? left < right : !preferred.contains(lhs.id) && preferred.contains(rhs.id)
        }?.id
    }

    nonisolated static func exhaustedUntil(_ state: AccountUsageState?) -> Date? {
        guard case let .fresh(snapshot)? = state else { return nil }
        let windows = [snapshot.primary, snapshot.secondary].compactMap(\.self).filter { $0.usedPercent >= 100 }
        return windows.compactMap(\.resetsAt).max()
    }

    /// Tells the session that asked why its worker does not start, without asking the user.
    func declineDelegation(_ id: String, requester: SessionID, reason: String) {
        CockpitDelegationFailures.reasons[id] = reason
        CockpitWorkerPlans.chosen[id] = nil
        CockpitModelRegistry.shared.noteStartFailure(reason)
        settleDelegationReceipt(id, state: .declined, reason: reason)
        CockpitOrchestrationLog.logger.notice(
            "delegation \(id, privacy: .public) not started: \(reason, privacy: .public)",
        )
        CockpitWorkerLinks.shared.queue(
            String(localized: "[Cockpit] Die Delegation \(id) startet nicht: \(reason) ", bundle: .main)
                + declinedDelegationNextStep(requester),
            for: requester, sender: .cockpit,
        )
        raiseDelegationFailureNotice(id, requester: requester, reason: reason)
    }

    func declinedDelegationNextStep(
        _ requester: SessionID,
        fallback: String = String(
            localized: """
            Prüfe den Originalbeleg und die Startkonfiguration. Plane denselben Auftrag nur bei bestätigter \
            Wirkungslosigkeit mit zulässiger Konfiguration neu; bei unbekanntem Startzustand zuerst abgleichen. \
            Bestehende Account-, Goal- und Berechtigungsbindungen bleiben verbindlich.
            """, bundle: .main,
        ),
    ) -> String {
        let lead = workspaceSessions.first { $0.id == requester }.flatMap { session in
            orchestration?.projectLead(for: session.projectID).flatMap(projectLeadSession)
        }
        return lead?.id == requester
            ? String(
                localized: """
                Entscheide selbst: warte auf den genannten Halter, reiche mit disjunkten owned_files neu ein \
                oder lass den Auftrag; setze die Workeraufgabe nicht selbst um. Den Nutzer fragst du nur bei \
                einer echten Nutzerentscheidung, einen projektübergreifenden Halter klärt der Orchestrator.
                """,
                bundle: .main,
            )
            : fallback
    }
}
