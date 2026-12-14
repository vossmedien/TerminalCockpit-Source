import AccountFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature
import PersistenceAPI
import SessionFeature

/// A delegation that leaves the provider to the Cockpit (`provider` none or `auto`, no named account,
/// no justified model) never ends on the first provider's refusal (TC#139, user rule 20.11.2026
/// "Stillstand ist nie still"). The fixed table runs first; when its provider has no admitted account,
/// the next provider takes the work in the lead's order Claude, OpenCode, Codex. A provider the project
/// does not admit is listed, not tried (OpenCode never in a customer project, so no free model there;
/// providers that run only when named). Every chosen account still passes the reserve and the user's stop
/// (`requireWork`). Only when no admitted provider takes it is the delegation declined, naming each
/// provider and its reason. A global stop or any other error ends the chain unchanged.
enum DelegationProviderFallback {
    struct Refusal: Equatable {
        /// nil: the table's own choice failed before it named a provider.
        let provider: WorkerProvider?
        let reason: String
    }

    static let order: [WorkerProvider] = [.claude, .opencode, .codex]

    static func applies(provider: String?, account: String?, explicitModel: Bool) -> Bool {
        guard account == nil, !explicitModel else { return false }
        let name = provider?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return name.isEmpty || name == "auto"
    }

    /// A refusal of one provider's accounts or models, which the next provider may answer.
    static func isProviderRefusal(_ error: any Error) -> Bool {
        if error is WorkerUnavailable || error is AccountWorkReserveError || error is OpenCodeSessionError {
            return true
        }
        if case SessionCommandError.workReserveReached = error {
            return true
        }
        switch error as? OrchestratorActionError {
        case .providerUnavailable?, .openCodeAccountMissing?: return true
        default: return false
        }
    }

    /// Why the project does not admit `provider` for an automatic start, or nil.
    static func projectRefusal(_ provider: WorkerProvider, isCustomerProject: Bool) -> String? {
        if provider == .opencode, isCustomerProject {
            return "Kundenprojekt: keine OpenCode-Worker und kein Gratismodell"
        }
        if provider == .opencode, !OpenCodeSessionSupport.workersEnabled {
            return "OpenCode-Worker sind ausgeschaltet"
        }
        guard AutomaticWorkerProviders.admits(provider.rawValue) else {
            return "\(provider.title) startet nur ausdrücklich genannt"
        }
        return nil
    }

    static func refusal(_ refusals: [Refusal]) -> WorkerUnavailable {
        let checked = refusals.map { refusal in
            let reason = refusal.reason.replacingOccurrences(of: " Nichts gestartet.", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(refusal.provider?.title ?? "Startwahl") (\(reason))"
        }.joined(separator: "; ")
        return WorkerUnavailable(
            reason: "Kein zulässiger Anbieter hat gerade Kontingent frei. Geprüft: \(checked). Nichts gestartet.",
        )
    }

    static func note(_ refusals: [Refusal], to provider: WorkerProvider) -> String {
        let from = refusals.map { $0.provider?.title ?? "Startwahl" }.joined(separator: ", ")
        return "Ausweichen auf \(provider.title): \(from) ohne zulässiges Konto (TC#139)."
    }

    /// `first` is the table's own attempt with the provider it chose; `attempt` plans on one provider;
    /// `admit` checks the account a plan chose (reserve, user stop) and throws to refuse it.
    @MainActor
    static func run<T>(
        admits: (WorkerProvider) -> String?,
        first: () async -> (provider: WorkerProvider?, result: Result<T, any Error>),
        attempt: (WorkerProvider, [Refusal]) async throws -> T,
        admit: (T) throws -> Void,
    ) async throws -> T {
        let initial = await first()
        var refusals: [Refusal] = []
        do {
            let planned = try initial.result.get()
            try admit(planned)
            return planned
        } catch where isProviderRefusal(error) {
            refusals.append(.init(provider: initial.provider, reason: error.localizedDescription))
        }
        for provider in order where provider != initial.provider {
            if let reason = admits(provider) {
                refusals.append(.init(provider: provider, reason: reason))
                continue
            }
            do {
                let planned = try await attempt(provider, refusals)
                try admit(planned)
                return planned
            } catch where isProviderRefusal(error) {
                refusals.append(.init(provider: provider, reason: error.localizedDescription))
            }
        }
        throw refusal(refusals)
    }

    /// Within a provider an account without a running worker or service comes first (TC#139); a busy one
    /// only when no idle one is admitted. `ranked` is the balancer's order; `peer` keeps the idle account
    /// within the first one's quota tier, so credits or an unconfirmed rest never beat confirmed quota.
    static func preferringIdle<Account>(
        _ ranked: [Account], load: (Account) -> Int, peer: (Account, Account) -> Bool = { _, _ in true },
    ) -> Account? {
        guard let best = ranked.first else { return nil }
        return ranked.first { peer(best, $0) && load($0) == 0 } ?? best
    }

    /// Confirmed quota (`expiringSoon`, `ample`) is one tier; every other standing is its own.
    static func quotaTier(_ standing: AccountBalancer.Standing) -> Int {
        standing <= .ample ? 0 : standing.rawValue
    }
}

extension CockpitRootView {
    /// The fixed table, followed by the provider chain for a request that leaves the provider open.
    func leadTableActionWithFallback(
        _ request: DelegationRequest, lead: WorkspaceSession, project: PersistedProject, jev: LeadJevClass?,
        explicit: Bool, note: String?, projectBinding: CockpitProjectAccountBinding.Resolved? = nil,
        strictBinding: Bool = false,
    ) async throws -> OrchestratorAction {
        // The routes before may have noted their failed choice; it is no load of this plan.
        CockpitWorkerPlans.chosen[request.id] = nil
        if let projectBinding {
            return try await boundLeadTableAction(
                request, lead: lead, project: project, jev: jev, explicit: explicit, note: note,
                binding: projectBinding,
            )
        }
        guard DelegationProviderFallback.applies(
            provider: request.provider, account: request.account, explicitModel: explicit,
        ) else {
            return try await leadTableAction(
                request, lead: lead, project: project, jev: jev, explicit: explicit, note: note,
                strictBinding: strictBinding,
            )
        }
        return try await runLeadProviderFallbackChain(
            request, lead: lead, project: project, jev: jev, explicit: explicit, note: note,
        )
    }

    private func boundLeadTableAction(
        _ request: DelegationRequest, lead: WorkspaceSession, project: PersistedProject, jev: LeadJevClass?,
        explicit: Bool, note: String?, binding: CockpitProjectAccountBinding.Resolved,
    ) async throws -> OrchestratorAction {
        do {
            return try await leadTableAction(
                request, lead: lead, project: project, jev: jev, explicit: explicit, note: note, strictBinding: true,
            )
        } catch where DelegationProviderFallback.isProviderRefusal(error) {
            throw CockpitProjectAccountBinding.unavailableError(binding, cause: error.localizedDescription)
        }
    }

    private func runLeadProviderFallbackChain(
        _ request: DelegationRequest, lead: WorkspaceSession, project: PersistedProject, jev: LeadJevClass?,
        explicit: Bool, note: String?,
    ) async throws -> OrchestratorAction {
        let isCustomer = CockpitCustomerProjects.isCustomer(project, settings: orchestration?.state.settings)
        return try await DelegationProviderFallback.run(
            admits: { DelegationProviderFallback.projectRefusal($0, isCustomerProject: isCustomer) },
            first: {
                var chosen: WorkerProvider?
                do {
                    let action = try await leadTableAction(
                        request, lead: lead, project: project, jev: jev, explicit: explicit, note: note,
                    ) { chosen = $0 }
                    return (chosen, .success(action))
                } catch {
                    return (chosen, .failure(error))
                }
            },
            attempt: { provider, refusals in
                var forced = request
                forced.provider = provider.rawValue
                let fallback = chainNote(request.id, refusals: refusals, to: provider)
                return try await leadTableAction(
                    forced, lead: lead, project: project, jev: jev, explicit: explicit,
                    note: Self.joinedNote(note, fallback),
                    codexChoice: provider == .codex ? codexChainChoice(request, project: project, jev: jev) : nil,
                )
            },
            admit: { action in
                guard let account = action.account.flatMap({ Self.spendingAccount($0) }) else { return }
                try CockpitAccountWorkReserve.shared.requireWork(account)
            },
        )
    }

    /// A new attempt: no earlier choice of this plan counts as load; the step is logged and noted.
    private func chainNote(
        _ delegation: String, refusals: [DelegationProviderFallback.Refusal], to provider: WorkerProvider,
    ) -> String {
        CockpitWorkerPlans.chosen[delegation] = nil
        let note = DelegationProviderFallback.note(refusals, to: provider)
        CockpitOrchestrationLog.logger.notice("delegation \(delegation, privacy: .public): \(note, privacy: .public)")
        return note
    }

    /// Within the balancer's order, an account without a running worker first in the first one's quota tier.
    func idleFirst(_ ranked: [AccountBalancer.Ranked]) -> AccountBalancer.Ranked? {
        let loads = automaticAccountLoads()
        let tier = { (ranked: AccountBalancer.Ranked) in DelegationProviderFallback.quotaTier(ranked.standing) }
        return DelegationProviderFallback.preferringIdle(
            ranked, load: { loads[$0.account.id] ?? 0 }, peer: { tier($0) == tier($1) },
        )
    }

    /// Routine and demanding work goes to Codex only on a model whose tier carries the class
    /// (`codexClassFallback`: Plus accounts default to the light `gpt-6-luna`); mechanical work takes the table.
    private func codexChainChoice(
        _ request: DelegationRequest, project: PersistedProject, jev: LeadJevClass?,
    ) throws -> CodexClassFallback? {
        let taskClass = WorkerTaskClassRouting.effectiveClass(
            explicit: false, jev: jev?.applied, lead: request.taskClass,
        ).0
        guard let taskClass, WorkerTaskClassRouting.staysOnOpus(taskClass) else { return nil }
        let parent = orchestration?.projectLead(for: project.id).flatMap(projectLeadSession)
        guard let choice = codexClassFallback(taskClass, parent: parent, projectID: project.id) else {
            throw WorkerUnavailable(reason: "kein Codex-Konto mit einem Modell für die Klasse \(taskClass.rawValue)")
        }
        return choice
    }
}
