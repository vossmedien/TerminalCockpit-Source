import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

/// D3 uses the existing work-package graph and persisted planning files, not a second scheduler.
enum CockpitDelegationDependencies {
    static func request(
        _ pending: PendingDelegation, source: CockpitProjectLeadDelegationSource, receipt: ExternalDelegationReceipt,
    ) -> DelegationRequest {
        var request = DelegationRequest(
            id: pending.id, task: pending.task, provider: pending.action.provider, reason: nil,
            workingDirectory: source.path, processAncestors: [], sessionID: pending.requester.rawValue.uuidString,
        )
        request.planID = receipt.planID
        request.dependsOn = receipt.dependsOn
        request.accountID = source.binding.accountID.rawValue.uuidString
        // A dependency wait reconstructs the request from the current lead source. Keep the exact
        // thread binding explicit so the later approval cannot fall back to a cwd-only match.
        request.sourceThreadID = source.binding.threadID
        request.sourceBindingIsExplicit = true
        request.contract = pending.action.contract
        request.account = pending.action.account
        request.model = pending.action.model
        request.reasoning = pending.action.reasoning
        request.goal = pending.action.goal
        request.planFirst = pending.action.planFirst
        request.taskClass = pending.action.taskClass
        request.placement = pending.action.placement
        request.continues = pending.action.continues
        request.allowOverlap = pending.action.allowOverlap ?? receipt.allowOverlap
        return request
    }

    struct Admission {
        let parent: OrchestrationTask
        let sources: [String]
        let dependencies: [OrchestrationWorkPackageID]
        let existing: OrchestrationWorkPackage?

        func requireReady(in state: OrchestrationState) throws {
            guard existing.map({ $0.status == .planned }) ?? true else { throw DelegationDependencyError.invalid }
            let known = state.workPackages + (state.archivedWorkPackages ?? [])
            // A cancelled or failed predecessor never becomes verified; its dependents are refused.
            guard !known.contains(where: {
                dependencies.contains($0.id) && [.cancelled, .failed].contains($0.status)
            }) else { throw DelegationDependencyError.invalid }
            guard dependencies.allSatisfy({ id in
                known.contains { $0.id == id && $0.status == .verified }
            }) else { throw DelegationDependencyError.waiting }
        }
    }

    static func resolve(
        _ request: DelegationRequest, binding: ProjectLeadBinding, state: OrchestrationState,
    ) throws -> Admission {
        try request.validateDependencies()
        guard let plan = request.planID,
              state.settings.projectLeads?.filter({ $0.projectID == binding.projectID }) == [binding],
              request.sessionID?.lowercased() == binding.sessionID.rawValue.uuidString.lowercased(),
              request.accountID?.lowercased() == binding.accountID.rawValue.uuidString.lowercased(),
              let parent = leadTask(of: binding, in: state) else { throw DelegationDependencyError.invalid }
        // Reuse the authoritative dependency/cycle validation, including restored graph state.
        _ = try state.bounded()
        let sources = [
            "delegation:" + request.id, "delegation-plan:" + plan,
            "delegation-lead:" + binding.id.uuidString, "delegation-cwd:" + request.workingDirectory,
        ]
        // Archived packages stay addressable: a later plan may depend on a long verified delegation. Their
        // owner is the one from before a later switch; restoring them follows the parent task again.
        let archived = state.archivedWorkPackages ?? []
        let known = state.workPackages + archived
        let owned = { (package: OrchestrationWorkPackage) in
            package.parentTaskID == parent.id && (package.owner == parent.responsibleSession
                || archived.contains { $0.id == package.id })
        }
        // A predecessor may come from another plan of the same lead binding in the same project folder (TC#355 B);
        // another lead, another folder or a delegation outside every plan stays refused.
        let dependencies = try (request.dependsOn ?? []).map { id in
            let matches = known.filter { $0.sourceReferences.contains("delegation:" + id) }
            guard matches.count == 1, let package = matches.first, owned(package),
                  package.sourceReferences.contains(where: { $0.hasPrefix("delegation-plan:") }),
                  sources.suffix(2).allSatisfy(package.sourceReferences.contains)
            else { throw DelegationDependencyError.invalid }
            return package.id
        }
        let matches = known.filter { $0.sourceReferences.contains(sources[0]) }
        guard matches.count <= 1 else { throw DelegationDependencyError.invalid }
        if let package = matches.first {
            guard owned(package), sources.allSatisfy(package.sourceReferences.contains),
                  package.dependencies == dependencies,
                  package.acceptanceCriteria == request.contract?.acceptanceCriteria,
                  package.writeBoundaries == request.contract?.ownedFiles
            else { throw DelegationDependencyError.invalid }
        }
        return .init(parent: parent, sources: sources, dependencies: dependencies, existing: matches.first)
    }

    /// Records the intake of a new plan part as a planned work package.
    @MainActor
    static func saveNewPackage(
        _ request: DelegationRequest, admission: Admission, in controller: OrchestrationController,
    ) async throws {
        let contract = try WorkerAdmission.completeContract(request.contract)
        try DelegationPlanEntryLimitError.check(contract)
        guard controller.state.admitsNewWorkPackage else { throw DelegationPlanCapacityError() }
        guard await controller.saveWorkPackage(.init(
            title: String(request.task.prefix(240)), sourceReferences: admission.sources,
            writeBoundaries: contract.ownedFiles, dependencies: admission.dependencies,
            acceptanceCriteria: contract.acceptanceCriteria,
            expectedReturn: "Originalreport und revisionsgebundene ausdrückliche Leadabnahme.",
            status: .planned, statusReason: nil, newEvidenceReferences: [], activeChildThreadID: nil,
        ), parentTaskID: admission.parent.id) else {
            throw controller.state.admitsNewWorkPackage
                ? DelegationDependencyError.invalid as any Error : DelegationPlanCapacityError()
        }
    }

    /// The lead's own task, exactly bound first. A runtime switch rebinds the lead at once while its task
    /// follows only with the next supervision (TC#132); in between, the one live task of the same tile and
    /// project serves. Another tile's task or two candidates never do.
    static func leadTask(of binding: ProjectLeadBinding, in state: OrchestrationState) -> OrchestrationTask? {
        let live = state.tasks.filter { task in
            !task.isArchived && task.responsibleSession.map {
                $0.sessionID == binding.sessionID && $0.projectID == binding.projectID
            } == true
        }
        if let exact = live.first(where: {
            $0.responsibleSession?.accountID == binding.accountID && $0.responsibleSession?.threadID == binding.threadID
        }) {
            return exact
        }
        return live.count == 1 ? live.first : nil
    }
}

/// TC#132: a plan refused at the package ceiling is full, not unknown.
struct DelegationPlanCapacityError: LocalizedError {
    var errorDescription: String? {
        "Planobergrenze erreicht (\(OrchestrationState.maximumWorkPackages) offene oder noch benötigte "
            + "Arbeitspakete). Abgeschlossene Pakete werden archiviert; offene erst abschließen oder verwerfen."
    }
}

/// TC#187 + Wave Model: a plan part over the work-package entry limit is too large, not unknown.
struct DelegationPlanEntryLimitError: LocalizedError, Equatable {
    /// Mirrors `normalizedWorkPackageDraft` in OrchestrationFeature (24 owned files for waves, 12 criteria).
    static let maximumEntries = 12
    static let maximumOwnedFiles = 24
    let field: String
    let limit: Int
    let count: Int

    init(field: String, count: Int, limit: Int = maximumEntries) {
        self.field = field
        self.limit = limit
        self.count = count
    }

    static func check(_ contract: DelegationContract) throws {
        let count = { (lines: [String]) in
            lines.count { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        let lists = [
            ("eigene Dateien", contract.ownedFiles, maximumOwnedFiles),
            ("Abnahmekriterien", contract.acceptanceCriteria, maximumEntries),
        ]
        for (field, lines, limit) in lists where count(lines) > limit {
            throw Self(field: field, count: count(lines), limit: limit)
        }
    }

    var errorDescription: String? {
        "Planauftrag zu groß: höchstens \(limit) \(field), angegeben \(count)."
    }
}

extension CockpitRootView {
    func refusesUnboundDependencyPlan(_ request: DelegationRequest) -> Bool {
        guard request.hasDependencyPlan, !isProjectLeadRequest(request) else { return false }
        let reason = DelegationDependencyError.invalid.localizedDescription
        if let requester = requester(of: request) {
            declineDelegation(request.id, requester: requester.id, reason: reason)
        } else {
            settleDelegationReceipt(request.id, state: .declined, reason: reason)
        }
        return true
    }

    /// Persist the intake before model selection. A report later updates this exact package.
    func registerDelegationDependencies(_ request: DelegationRequest, binding: ProjectLeadBinding) async throws {
        guard request.hasDependencyPlan else { return }
        guard let controller = orchestration else { throw OrchestrationError.unavailable }
        guard let project = projectController.listedProjects.first(where: { $0.id == binding.projectID }),
              request.targetProject.map({ Self.resolveDelegationProject($0, in: [project])?.id == project.id }) ?? true
        else { throw DelegationDependencyError.invalid }
        let admission = try CockpitDelegationDependencies.resolve(request, binding: binding, state: controller.state)
        if admission.existing == nil {
            try await CockpitDelegationDependencies.saveNewPackage(request, admission: admission, in: controller)
        }
        guard controller.projectLead(for: binding.projectID) == binding else {
            throw DelegationDependencyError.invalid
        }
        let current = try CockpitDelegationDependencies.resolve(request, binding: binding, state: controller.state)
        let inbox = DelegationInbox.standard
        guard let package = current.existing, var receipt = inbox.sessionReceipt(id: request.id),
              receipt.planID == request.planID, receipt.dependsOn == request.dependsOn,
              receipt.workPackageID == nil || receipt.workPackageID == package.id
        else { throw DelegationDependencyError.invalid }
        receipt.workPackageID = package.id
        receipt.planTree = CockpitDecompositionIntake.tree(
            request,
            siblings: CockpitDecompositionIntake.siblings(
                of: request, projectID: binding.projectID, inbox: inbox,
            ),
            workPackages: controller.state.workPackages + (controller.state.archivedWorkPackages ?? []),
        )
        try inbox.save(receipt)
        try current.requireReady(in: controller.state)
    }

    /// Called by the existing worker authority before approval, lease, worktree, launch and input.
    func requireDelegationDependencies(
        _ pending: PendingDelegation,
        source: CockpitProjectLeadDelegationSource,
    ) throws {
        let inbox = DelegationInbox.standard
        let hasIntake = orchestration?.state.workPackages.contains {
            $0.sourceReferences.contains("delegation:" + pending.id)
        } == true
        guard let receipt = inbox.sessionReceipt(id: pending.id) else {
            guard !hasIntake, inbox.isExternalReceiptMissing(id: pending.id) else {
                throw DelegationDependencyError.invalid
            }
            return // Legacy helpers have no plan metadata.
        }
        guard receipt.planID != nil || receipt.dependsOn != nil else {
            guard !hasIntake else { throw DelegationDependencyError.invalid }
            return
        }
        guard let controller = orchestration, controller.projectLead(for: source.binding.projectID) == source.binding
        else { throw DelegationDependencyError.invalid }
        let request = CockpitDelegationDependencies.request(pending, source: source, receipt: receipt)
        let admission = try CockpitDelegationDependencies.resolve(
            request,
            binding: source.binding,
            state: controller.state,
        )
        guard let package = admission.existing, package.id == receipt.workPackageID else {
            throw DelegationDependencyError.invalid
        }
        try admission.requireReady(in: controller.state)
    }

    /// If acceptance was revoked or an `owned_files` overlap appeared while awaiting approval, retain
    /// the original undecided request. An approved/uncertain start never returns to planning.
    func deferDependencyApproval(_ pending: PendingDelegation, error: any Error) -> Bool {
        guard let dependency = error as? DelegationDependencyError, dependency.isWaiting,
              let source = pending.projectLead,
              let receipt = DelegationInbox.standard.sessionReceipt(id: pending.id),
              CockpitDelegationDeferrals.mayPlan(receipt) else { return false }
        if case .waiting = dependency, receipt.planID == nil {
            return false
        }
        return deferDelegation(
            CockpitDelegationDependencies.request(pending, source: source, receipt: receipt),
            requester: pending.requester, reason: error.localizedDescription, error: dependency,
        )
    }

    /// The existing cycle wakes only when both dependency state and file overlap permit progress or need rejection.
    func delegationDependenciesChanged(_ request: DelegationRequest) -> Bool {
        if request.hasDependencyPlan {
            guard let controller = orchestration else { return false }
            guard let lead = requester(of: request), let binding = controller.projectLead(for: lead.projectID) else {
                return true
            }
            do {
                let admission = try CockpitDelegationDependencies.resolve(
                    request,
                    binding: binding,
                    state: controller.state,
                )
                try admission.requireReady(in: controller.state)
            } catch DelegationDependencyError.waiting {
                // The gate holds it now, whatever the last attempt ran into (a coordinator not back yet).
                CockpitDelegationDeferrals.noteWaiting(
                    request.id, reason: DelegationDependencyError.waiting.localizedDescription,
                )
                return false
            } catch { return true }
        }
        return overlapPrerequisiteCleared(request)
    }
}
