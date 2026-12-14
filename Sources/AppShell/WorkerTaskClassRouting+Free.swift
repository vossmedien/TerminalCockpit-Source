import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionFeature

extension WorkerTaskClassRouting {
    static func freeRoute(
        explicit: Bool, requestedProvider: String?, requestedAccount: String?,
        jev: DelegationTaskClass?, lead: DelegationTaskClass?,
        free: (DelegationTaskClass) -> FreeModelCatalogEntry?,
    ) -> Outcome? {
        guard requestedProvider == nil, requestedAccount == nil else { return nil }
        let (taskClass, source) = effectiveClass(explicit: explicit, jev: jev, lead: lead)
        guard !explicit, let taskClass, let entry = free(taskClass) else { return nil }
        let note = "Aufgabenklasse \(taskClass.rawValue): kostenloses OpenCode-Modell \(entry.qualifiedID) "
            + "(Datenschutz: \(entry.dataPolicy.rawValue))."
        return .init(
            taskClass: taskClass, source: source,
            selection: .init(model: entry.qualifiedID, reasoningEffort: OpenCodeSessionSupport.effort), note: note,
        )
    }

    static func isExplicitProvider(_ provider: String?) -> Bool {
        let name = provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return !name.isEmpty && name != "auto"
    }

    static func openCodeProviderAdmits(
        _ provider: String?, taskClass _: DelegationTaskClass, modelReason _: String?,
    ) -> (admits: Bool, note: String?) {
        let name = provider?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if ["", "auto", WorkerProvider.opencode.rawValue].contains(name) {
            return (true, nil)
        }
        return (false, nil)
    }

    static func requireFreeClass(_ taskClass: DelegationTaskClass?) throws {
        guard let taskClass, FreeWorkerModelChoice.Enabled.current.classes.contains(taskClass.rawValue) else {
            let enabled = FreeWorkerModelChoice.Enabled.current.classes.sorted().joined(separator: ", ")
            throw WorkerUnavailable(reason: String(
                localized: "OpenCode-Worker nur mit task_class \(enabled). Nichts gestartet.", bundle: .main,
            ))
        }
    }
}

extension CockpitRootView {
    func openCodeClassRoute(
        _ request: DelegationRequest, project: PersistedProject, jev: DelegationTaskClass?,
    ) -> RegistryWorkerRoute? {
        guard request.account == nil, request.model == nil, request.planFirst != true,
              CockpitProjectAccountBindingStore.accountID(for: project.id) == nil,
              OpenCodeSessionSupport.workersEnabled,
              !CockpitCustomerProjects.isCustomer(project, settings: orchestration?.state.settings) else { return nil }
        let (taskClass, source) = WorkerTaskClassRouting.effectiveClass(
            explicit: false, jev: jev, lead: request.taskClass,
        )
        guard let taskClass, FreeWorkerModelChoice.Enabled.current.classes.contains(taskClass.rawValue) else {
            return nil
        }
        let provider = WorkerTaskClassRouting.openCodeProviderAdmits(
            request.provider, taskClass: taskClass, modelReason: request.modelReason,
        )
        guard provider.admits else { return nil }
        do {
            let account = try openCodeWorkerAccount(explicit: nil, delegation: request.id)
            let selection = try openCodeWorkerSelection(
                model: nil, taskClass: taskClass, planFirst: nil, project: project, account: account,
            )
            CockpitWorkerPlans.note(request.id, account: account)
            let note = (provider.note.map { $0 + " " } ?? "") + "Aufgabenklasse \(taskClass.rawValue): OpenCode "
                + "\(selection.model) (Go vor Gratismodell, Nutzerentscheidung 12.11.2026)."
            return .init(
                provider: .opencode, account: account, selection: selection,
                routing: .init(taskClass: taskClass, source: source, selection: selection, note: note),
            )
        } catch {
            CockpitOrchestrationLog.logger.notice(
                "opencode class route \(request.id, privacy: .public): \(error.localizedDescription, privacy: .public)",
            )
            return nil
        }
    }

    /// The worker's provider and, for the free route, its finished selection; nil keeps D1's routing.
    /// `codex` is the fallback for routine and demanding work no Claude account admits.
    func leadWorkerProvider(
        _ request: DelegationRequest, project: PersistedProject, jev: LeadJevClass?, explicit: Bool,
    ) throws -> (provider: WorkerProvider, free: WorkerTaskClassRouting.Outcome?, codex: CodexClassFallback?) {
        let parent = orchestration?.projectLead(for: project.id).flatMap(projectLeadSession)
        let requestedProvider = request.provider ?? request.model.flatMap {
            WorkerModelCompatibility.provider(ofModel: $0)?.rawValue
        }
        let binding = automaticWorkerAccount(provider: requestedProvider, projectID: project.id, parent: parent)
        let boundProvider = binding.map { limitSwitchProvider($0) }
            .flatMap { AutomaticWorkerProviders.admits($0, named: requestedProvider) ? $0 : nil }
        let isCustomer = CockpitCustomerProjects.isCustomer(project, settings: orchestration?.state.settings)
        // Plan-first needs a provider with the Cockpit's plan approval; OpenCode has none (requireNoPlan).
        if request.planFirst != true, !isCustomer, let free = WorkerTaskClassRouting.freeRoute(
            explicit: explicit, requestedProvider: request.provider ?? boundProvider, requestedAccount: request.account,
            jev: jev?.applied, lead: request.taskClass,
            free: { OpenCodeFreeModels.shared.freeWorkerModel(for: project, taskClass: $0) },
        ) {
            return (.opencode, free, nil)
        }
        let settings = orchestration?.state.settings
        let taskClass = WorkerTaskClassRouting.effectiveClass(
            explicit: explicit, jev: jev?.applied, lead: request.taskClass,
        ).0
        let explicitProvider = WorkerTaskClassRouting.isExplicitProvider(request.provider)
        let opus = !explicit && request.account == nil && WorkerTaskClassRouting.staysOnOpus(taskClass)
        let codex = opus && !explicitProvider
            ? taskClass.flatMap { codexClassFallback($0, parent: parent, projectID: project.id) } : nil
        let provider = try WorkerProvider.requested(WorkerModelCompatibility.scheduledProvider(
            explicit: explicitProvider ? request.provider : (codex.map { _ in WorkerProvider.codex.rawValue }
                ?? (opus ? WorkerProvider.claude.rawValue : nil)),
            accountProvider: request.account.flatMap(accountProvider) ?? boundProvider, model: request.model,
            coordinator: settings?.modelStrategy.selection?.effectiveProvider,
            orchestratorAccountProvider: settings?.orchestratorAccountID
                .flatMap { managedAccountProvider($0.rawValue.uuidString) }
                .flatMap { AutomaticWorkerProviders.admits($0) ? $0 : nil },
        ))
        if provider == .opencode {
            try WorkerTaskClassRouting.requireFreeClass(taskClass)
        }
        return (provider, nil, codex)
    }
}
