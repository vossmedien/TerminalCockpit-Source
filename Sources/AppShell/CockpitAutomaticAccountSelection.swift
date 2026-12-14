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

    static func registerPermits(_ account: AccountID, boundTo binding: AccountID?) -> Bool {
        OpenCodeSessionSupport.isOpenCodeAccount(account) || permits(account, boundTo: binding)
    }

    static func available(_ binding: AccountID?, admits: (AccountID) -> Bool) -> AccountID? {
        binding.flatMap { admits($0) ? $0 : nil }
    }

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

    func withAvailableRequestedAccount(
        _ request: DelegationRequest, projectBinding: AccountID? = nil,
    ) -> DelegationRequest {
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
