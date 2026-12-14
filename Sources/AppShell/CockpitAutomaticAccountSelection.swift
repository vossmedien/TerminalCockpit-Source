import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import UsageFeature

/// Account intent constrains the existing balancer until the bound account is exhausted or reserve-held.
enum CockpitAutomaticAccountSelection {
    static func boundAccount(
        provider: String?, project: AccountID?, parent: AccountID?, coordinator: AccountID?,
        providerOf: (AccountID) -> String,
    ) -> AccountID? {
        [project, parent, coordinator].compactMap(\.self).first {
            provider == nil || providerOf($0) == provider
        }
    }

    /// Why a delegation's worker runs on another account than it named; its start receipt records this
    /// note once `state == .started`.
    @MainActor static var substitutions: [String: String] = [:]

    @MainActor static func noteStartReason(_ delegation: String, note: String) {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let existing = substitutions[delegation], !existing.contains(trimmed) {
            substitutions[delegation] = existing + " " + trimmed
        } else {
            substitutions[delegation] = trimmed
        }
    }

    static func permits(_ account: AccountID, boundTo binding: AccountID?) -> Bool {
        binding == nil || binding == account
    }

    /// The register's filter for mechanical work. The binding keeps quota accounts; the free OpenCode
    /// account uses no quota, so its models stay candidates wherever their own rules allow them
    /// (customer projects, enabled classes, recorded data policy). Every lead is bound to its own Claude
    /// account, which kept mechanical work on Haiku there (2ebc4881, user finding 26.10.2026).
    static func registerPermits(_ account: AccountID, boundTo binding: AccountID?) -> Bool {
        OpenCodeSessionSupport.isOpenCodeAccount(account) || permits(account, boundTo: binding)
    }

    /// A binding binds until `releases` lets its account go. User decision 25.10.2026:
    /// an exhausted or reserve-held account ("Claude Mainy", 0 %) is skipped, and the balancer takes an
    /// available account of the same provider instead of asking the user ("Zweitaccount !!").
    static func available(_ binding: AccountID?, admits: (AccountID) -> Bool) -> AccountID? {
        binding.flatMap { admits($0) ? $0 : nil }
    }

    /// Only exhaustion or a reserve releases a bound or named account (user rule 25.10.2026). A /usage
    /// older than 300 s is a wait on that account: its refusal stands instead of a start on another account.
    static func releases(reserved: Bool, quotaRefusal: String?) -> Bool {
        guard !reserved else { return true }
        guard let quotaRefusal else { return false }
        return quotaRefusal != AutomaticWorkAdmission.refusal(remaining: nil)
    }
}

extension CockpitRootView {
    func automaticWorkerAccount(
        provider: String?, projectID: ProjectID?, parent: WorkspaceSession? = nil,
    ) -> AccountID? {
        let project = (projectID ?? parent?.projectID).flatMap {
            CockpitLastSessionSettings.load(for: $0, includingGlobalFallback: false)
        }
        let coordinator = try? bulkCoordinatorTarget().accountID
        let bound = CockpitAutomaticAccountSelection.boundAccount(
            provider: provider, project: project?.accountID, parent: parent?.accountID, coordinator: coordinator,
            providerOf: { id in
                project?.accountID == id && project?.isClaude == true
                    ? WorkerProvider.claude.rawValue : limitSwitchProvider(id)
            },
        )
        // Without a named provider the binding also names it; it stays, so the provider choice keeps it
        // and the provider's own call (`workerAccount`) releases only the account.
        guard provider != nil else { return bound }
        // An account billed per use never takes automatic work, so a binding to it does not hold the others
        // back (it never reports exhaustion); a named account stays exact (`withAvailableRequestedAccount`).
        let available = CockpitAutomaticAccountSelection.available(bound) {
            !releasesAccountIntent($0) && !accountBillsPerUse($0)
        }
        if let bound, available == nil {
            CockpitOrchestrationLog.logger.notice(
                "account binding \(bound.rawValue.uuidString, privacy: .public) unavailable; balancer chooses",
            )
        }
        return available
    }

    /// An OpenCode account has no quota figure in `quotaRefusal`; one the register passes over (neither
    /// its free models nor its Go route open) releases a binding like a reserve does (TC#50). An account
    /// whose provider refused work for lack of credit releases it too (`accountOutOfCredit`, TC#70).
    func releasesAccountIntent(_ account: AccountID) -> Bool {
        CockpitAutomaticAccountSelection.releases(
            reserved: CockpitAccountWorkReserve.shared.blocked[account] != nil || openCodeAccountIsPassedOver(account),
            quotaRefusal: quotaRefusal(account) ?? accountOutOfCredit(account),
        )
    }

    /// `automaticAccountWorkRefusal` on the same fresh figures without the session count, which it checks
    /// first and which would hide an exhausted quota.
    func quotaRefusal(_ account: AccountID) -> String? {
        let settings = orchestration?.state.settings ?? .init()
        let claude = ClaudeAccountsController.shared.account(account)
        let requiresQuota = accountBilling(account) == .subscription
        let freshClaude = CockpitUsageBridge.shared.claude[account.rawValue.uuidString]
            .flatMap { (0 ... 300).contains(Date().timeIntervalSince($0.capturedAt)) ? $0 : nil }
        let usage = usageController.state(for: account)
        let remaining = claude != nil
            ? Self.claudeRemaining(freshClaude, model: "") : CockpitAccountWorkReserve.remaining(usage)
        let spendControlReached = usage?.snapshot.map {
            $0.isFresh() && $0.fetchedAt <= Date() && $0.spendControlReached == true
        } ?? false
        return AutomaticWorkAdmission.refusal(
            remaining: remaining, requiresQuota: requiresQuota, minimum: settings.automaticWorkMinimum,
            creditsAvailable: claude == nil && CockpitAccountWorkReserve.creditsAvailable(usage),
            spendControlReached: claude == nil && spendControlReached,
        )
    }

    /// A named worker account that is exhausted or reserve-held is dropped, keeping its provider, so the
    /// automatic choice takes another account of that provider; with an old /usage it stays named and its
    /// refusal stands. The leads' role files named the
    /// exhausted "Claude Mainy" for every worker; delegation 784ec635 was refused with "Rest 0 %".
    /// An OpenCode account gives way the same way once the register passes it over (TC#50). At its free
    /// limit alone it stays named for the Go route (the saving mode's; the everyday mode refuses that
    /// start), with its Go allowance used up alone for the free models.
    func withAvailableRequestedAccount(
        _ request: DelegationRequest, projectBinding: AccountID? = nil,
    ) -> DelegationRequest {
        // A project-wide account binding or a justified account choice stays exact: if exhausted or
        // reserve-held, the start refuses visibly instead of substituting another account (TC#306).
        let reason = request.modelReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard projectBinding == nil, reason.isEmpty, let reference = request.account else { return request }
        guard let provider = (request.provider ?? accountProvider(reference)).flatMap(WorkerProvider.init(rawValue:)),
              let account = try? workerAccountReference(reference, provider: provider),
              releasesAccountIntent(account) else { return request }
        let line = "delegation \(request.id): requested account \(account.rawValue.uuidString) unavailable, "
            + "another \(provider.rawValue) account is chosen"
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        CockpitAutomaticAccountSelection.noteStartReason(
            request.id,
            note: "Angefragtes Konto \(reference) ist erschöpft oder hält seine Reserve; "
                + "der Worker startet auf einem verfügbaren \(provider.title)-Konto (accountID).",
        )
        var request = request
        request.account = nil
        request.provider = provider.rawValue
        return request
    }
}
