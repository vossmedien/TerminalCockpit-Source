import CockpitInboxFeature
import CoreDomain
import Foundation
import OpenCodeAdapter
import OrchestrationFeature
import PersistenceAPI

/// The saving mode's one enforcement point (ADR 0057). It turns settings, project and the resolved
/// worker into a `SpendingPolicy` request, refuses with a reason and a concrete alternative, and
/// records a used one-off approval. It runs at planning and again immediately before the native
/// start, so a start that bypasses the plan and a restart are checked as well.
extension CockpitRootView {
    /// Where the check runs: planning reserves a one-off approval, the effect consumes it (D4).
    enum SpendingStage {
        case planning
        case effect
    }

    func requireSpendingAllowed(
        _ action: OrchestratorAction, project: PersistedProject, delegation: String, account: AccountID? = nil,
        stage: SpendingStage = .planning, subject: SpendingSubject = .worker,
    ) async throws {
        try await requireSpendingAllowed(
            provider: action.provider, model: action.model, effort: action.reasoning, taskClass: action.taskClass,
            account: account ?? action.account.flatMap { Self.spendingAccount($0) },
            project: project, delegation: delegation, stage: stage, subject: subject,
        )
    }

    /// An action names its account as a UUID or, for OpenCode, by its alias. A name that resolves to
    /// no listed account stays nil instead of silently becoming a default profile.
    static func spendingAccount(
        _ reference: String, defaults: UserDefaults = .cockpit,
    ) -> AccountID? {
        let text = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let uuid = UUID(uuidString: text) {
            return AccountID(rawValue: uuid)
        }
        return OpenCodeAccountStore.account(matching: text, defaults: defaults)?.id
    }

    func requireSpendingAllowed(
        provider: String?, model: String?, effort: String?, taskClass: DelegationTaskClass?,
        account: AccountID?, project: PersistedProject, delegation: String, stage: SpendingStage = .planning,
        allowsEscalation: Bool = true, subject: SpendingSubject = .worker,
        catalogOverride: [SpendingModel]? = nil,
    ) async throws {
        let settings = orchestration?.state.settings ?? OrchestrationSettings()
        guard settings.effectiveSpendingMode == .saving else { return }
        let worker = WorkerProvider(provider)
        let classification = settings.dataClassification(
            projectID: project.id.rawValue.uuidString, name: project.name,
            path: project.canonicalPath, groupName: project.groupName,
        )
        let projectID = project.id.rawValue.uuidString.lowercased()
        let catalog: [SpendingModel] = if let catalogOverride {
            catalogOverride
        } else {
            await spendingCatalog(worker, account: account)
        }
        let request = SpendingRequest(
            taskClass: taskClass, provider: worker?.rawValue, model: model, effort: effort, accountID: account,
            isSubscriptionAccount: isSubscriptionAccount(worker, account: account),
            dataClass: classification.dataClass, dataReleasedAt: classification.releasedAt,
            catalog: catalog, delegationID: delegation,
            projectID: projectID, subject: subject,
        )
        switch SpendingPolicy.resolve(
            request, mode: .saving, profile: settings.workerProfile,
            escalation: escalationFor(settings, delegation: delegation, allowsEscalation: allowsEscalation),
        ) {
        case .everyday:
            return
        case let .allowed(permission):
            try await allow(
                permission, delegation: delegation, projectID: projectID, stage: stage,
                allowsEscalation: allowsEscalation, classification: classification,
            )
        case let .refused(refusal):
            let line = "spar-modus " + delegation + ": " + String(describing: refusal)
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
            throw WorkerUnavailable(reason: Self.spendingRefusalMessage(refusal, settings: settings, project: project))
        }
    }

    /// Records the permission and consumes the one-off approval atomically; a parallel start that
    /// lost the race is refused instead of running on an approval the other run already took.
    private func allow(
        _ permission: SpendingPermission, delegation: String, projectID: String?, stage: SpendingStage,
        allowsEscalation: Bool, classification: ProjectDataClassification,
    ) async throws {
        CockpitOrchestrationLog.logger.notice(
            "spar-modus \(delegation, privacy: .public): \(permission.note, privacy: .public)",
        )
        if permission.usedEscalation {
            guard await applySpendingEscalation(
                delegation: delegation, projectID: projectID, stage: stage,
                consume: allowsEscalation, required: true,
            ) else {
                throw WorkerUnavailable(reason: String(
                    localized: """
                    Spar-Modus: Die einmalige Freigabe wurde inzwischen von einem anderen Start \
                    verbraucht. Erteile sie neu oder wähle das Profil.
                    """,
                    bundle: .main,
                ))
            }
        }
        noteDelegationSpending(delegation, classification: classification)
    }

    /// A free approval is bound to the run that claims it first. An automatic restore may continue an
    /// already reserved run but never consumes a free approval for another project (review 6, point 6).
    private func escalationFor(
        _ settings: OrchestrationSettings, delegation: String, allowsEscalation: Bool,
    ) -> SpendingEscalationGrant? {
        guard !allowsEscalation else { return settings.spendingEscalation }
        guard let grant = settings.spendingEscalation, grant.usedBy == delegation, grant.consumedAt == nil
        else { return nil }
        return grant
    }

    /// The effect check for a start the plan did not route: a runtime switch, a reopen, a goal resume
    /// or a restore also launch a process with a target model, account and project (ADR 0057 point 4).
    func requireStartSpendingAllowed(
        projectID: ProjectID?, provider: String?, model: String?, effort: String?, account: AccountID?,
        delegation: String, allowsEscalation: Bool = true, subject: SpendingSubject = .worker,
        catalogOverride: [SpendingModel]? = nil,
    ) async throws {
        guard orchestration?.state.settings.effectiveSpendingMode == .saving else { return }
        // A start without a project, or with one the app cannot resolve, is not approved. The saving
        // mode lets unknown data through for nobody (review 5, point 8); the everyday mode returns above.
        guard let projectID else {
            throw WorkerUnavailable(reason: String(
                localized: "Spar-Modus: Der Start nennt kein Projekt; ohne Projekt keine Freigabe.",
                bundle: .main,
            ))
        }
        guard let project = projectController.projects.first(where: { $0.id == projectID }) else {
            throw WorkerUnavailable(reason: String(
                localized: "Spar-Modus: Das Projekt dieses Starts ist unbekannt; nichts gestartet.",
                bundle: .main,
            ))
        }
        try await requireSpendingAllowed(
            provider: provider, model: model, effort: effort, taskClass: nil, account: account,
            project: project, delegation: delegation, stage: .effect, allowsEscalation: allowsEscalation,
            subject: subject, catalogOverride: catalogOverride,
        )
    }

    /// The same check for a session about to be launched again; its tile names project, provider,
    /// model and account. An automatic restore never consumes a free approval (review 6, point 6).
    func requireSessionStartSpendingAllowed(
        _ session: WorkspaceSession, reason: String, allowsEscalation: Bool = true,
        subject: SpendingSubject = .worker, catalogOverride: [SpendingModel]? = nil,
    ) async throws {
        try await requireStartSpendingAllowed(
            projectID: session.projectID, provider: spendingProvider(of: session)?.rawValue,
            model: session.model, effort: session.reasoning, account: session.accountID,
            delegation: spendingDelegation(for: session, reason: reason),
            allowsEscalation: allowsEscalation, subject: subject, catalogOverride: catalogOverride,
        )
    }

    /// The delegation a session runs for. A one-off approval is reserved for exactly that delegation;
    /// a restore key (`start:restore:…`) never matches it, so a woken escalated worker stayed refused
    /// (review 8, point 11). Without a known delegation the start keeps its own key.
    func spendingDelegation(for session: WorkspaceSession, reason: String) -> String {
        if let delegation = CockpitWorkerLinks.shared.links[session.id]?.delegationID {
            return delegation
        }
        if let receipt = NativeInstructionJournal.shared.records.values.first(where: {
            $0.receipt.target.sessionID == session.id
        }), receipt.receipt.intentID.hasPrefix("worker-handoff:") {
            return String(receipt.receipt.intentID.dropFirst("worker-handoff:".count))
        }
        return "start:\(reason):\(session.id.rawValue.uuidString)"
    }

    /// The provider a tile runs on, as the spending rule names it: OpenCode and Claude by their own
    /// path, DeepSeek by its account, everything else on the Codex path.
    /// The provider a switch's **target** runs on. The source's provider names the wrong row and
    /// refused a switch onto the profile (review 5, point 15).
    func spendingProvider(of target: SessionRuntimeTarget) -> WorkerProvider? {
        if OpenCodeSessionSupport.isOpenCodeAccount(target.accountID) {
            return .opencode
        }
        if target.provider == .claude {
            return .claude
        }
        if target.provider == .openCode {
            return .opencode
        }
        if target.provider == .deepSeek {
            return .deepseek
        }
        return accountController.accounts.first { $0.id == target.accountID }?.usageProvider == .deepseek
            ? .deepseek : .codex
    }

    func spendingProvider(of session: WorkspaceSession) -> WorkerProvider? {
        if OpenCodeSessionSupport.isOpenCodeAccount(session.accountID) {
            return .opencode
        }
        if session.isClaudeSession {
            return .claude
        }
        return accountController.accounts.first { $0.id == session.accountID }?.usageProvider == .deepseek
            ? .deepseek : .codex
    }
}

/// The user's language for a refusal: what was refused and what to do instead. Never a bare "no".
private extension CockpitRootView {
    static func spendingRefusalMessage(
        _ refusal: SpendingRefusal, settings: OrchestrationSettings, project: PersistedProject,
    ) -> String {
        SpendingRefusalText.message(refusal, settings: settings, project: project)
    }
}
