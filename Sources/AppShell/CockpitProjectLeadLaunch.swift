import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import SessionFeature

extension CockpitRootView {
    func performAutomaticProjectLeadLaunch(_ assignment: ProjectLeadAssignment) async throws -> UserInstructionOutcome {
        let journal = NativeInstructionJournal.shared
        guard let record = try await journal.lookup(assignment.id.uuidString),
              let plan = record.receipt.launchPlan,
              ProjectLeadLaunchOrigin.allows(record.senderIdentifier),
              assignment.provisioning?.requestID != assignment.id,
              let project = projectController.listedProjects.first(where: { $0.id == assignment.projectID }) else {
            throw ProjectLeadBindingError.invalid
        }
        try requireAutomaticProjectLeadLaunch(assignment, inventoryIsReady: { automaticProjectLeadInventoryIsReady })
        try CockpitAutonomousWorkerAuthority.require(record.receipt)
        guard record.receipt.target.sessionID == assignment.provisioningSessionID,
              reservedWorkerIDIsAvailable(assignment.provisioningSessionID),
              try await journal.beginPlannedLaunch(record.receipt.intentID) else {
            throw ProjectLeadBindingError.invalid
        }
        do {
            _ = try await launchWorker(
                WorkerProvider.requested(plan.providerIdentifier), project: project, directory: plan.workingDirectory,
                preferring: nil,
                model: plan.model, reasoning: plan.reasoningEffort, accountID: record.receipt.target.accountID,
                reservedSessionID: assignment.provisioningSessionID, permissions: plan.permissions,
                spendingDelegation: assignment.id.uuidString, spendingSubject: .lead,
                authorizeLaunch: {
                    try requireAutomaticProjectLeadLaunch(
                        assignment, inventoryIsReady: { automaticProjectLeadInventoryIsReady },
                    )
                    try CockpitAutonomousWorkerAuthority.require(record.receipt)
                },
            )
            return try await completeAutomaticProjectLeadLaunch(record, assignment: assignment)
        } catch {
            try? await journal.markLaunchUnknown(
                record.receipt.intentID, reason: error.localizedDescription,
            )
            if let current = try? await journal.lookup(record.receipt.intentID) {
                return Self.automaticProjectLeadLaunchOutcome(current.receipt)
            }
            throw error
        }
    }

    /// A fixed coordinator choice applies to a new lead on every account of its provider; a dynamic Claude
    /// strategy goes through the register (`projectLeadSelection`). Automatic Codex selection keeps the
    /// existing worker/project/catalog decision.
    func projectLeadRuntime(
        for project: PersistedProject,
    ) async throws -> (provider: WorkerProvider, account: AccountID, selection: SessionModelSelection) {
        let settings = orchestration?.state.settings
        // A lead is not a delegated worker: the saving mode's cost profile never routes it (ADR 0039,
        // review 7, blocker 2). Only the project data and the target's recorded policy are checked at
        // the start, by the same gate as for any other launch.
        let strategy = settings?.modelStrategy
        let provider = Self.projectLeadProvider(strategy?.selection)
        let account = try selectedWorkerAccount(provider, preferring: nil, explicit: nil)
        if let configured = Self.projectLeadConfiguredSelection(strategy) {
            return await (provider, account, confirmedLeadSelection(on: account, configured: configured))
        }
        return await (provider, account, workerModel(for: account, project: project, provider: provider))
    }

    static func projectLeadProvider(_ coordinator: OrchestrationModelSelection?) -> WorkerProvider {
        switch coordinator?.effectiveProvider {
        case .claudeCode: .claude
        case .openCode: .opencode
        default: .codex
        }
    }

    static func projectLeadConfiguredSelection(_ strategy: OrchestrationModelStrategy?) -> SessionModelSelection? {
        guard let strategy, let selection = strategy.selection,
              strategy.kind == .fixed || selection.effectiveProvider == .claudeCode
              || selection.effectiveProvider == .openCode else { return nil }
        // OpenCode takes no Cockpit effort; the tile records the provider's own default.
        let effort = selection.effectiveProvider == .openCode
            ? OpenCodeSessionSupport.effort : selection.reasoningEffort ?? "medium"
        return .init(model: selection.model, reasoningEffort: effort)
    }

    private func completeAutomaticProjectLeadLaunch(
        _ record: NativeInstructionRecord, assignment: ProjectLeadAssignment,
    ) async throws -> UserInstructionOutcome {
        let journal = NativeInstructionJournal.shared
        guard let session = workspaceSessions.first(where: { $0.id == assignment.provisioningSessionID }),
              Self.plannedWorkerMatches(record.receipt, session: session) else {
            throw ProjectLeadBindingError.invalid
        }
        let target = await nativeInstructionTarget(session)
        try CockpitAutonomousWorkerAuthority.require(record.receipt)
        _ = try await journal.bindPlannedLaunch(record.receipt.intentID, to: target)
        guard await persistSessionsAndTiles() else { throw ProjectLeadBindingError.invalid }
        try CockpitAutonomousWorkerAuthority.require(record.receipt)
        if let current = try await journal.lookup(record.receipt.intentID) {
            try CockpitAutonomousWorkerAuthority.require(current.receipt)
            CockpitWorkerLinks.shared.queueNativeInstruction(current)
        }
        await reconcileAutomaticProjectLeadLaunch(assignment)
        deliverQueuedInputs()
        guard let current = try await journal.lookup(record.receipt.intentID) else {
            throw ProjectLeadBindingError.invalid
        }
        return Self.automaticProjectLeadLaunchOutcome(current.receipt)
    }

    /// Only an already bound original generation may acquire its materialized native thread. Never launches.
    func reconcileAutomaticProjectLeadLaunch(_ assignment: ProjectLeadAssignment) async {
        guard let controller = orchestration, assignment.provisioning != nil else { return }
        let journal = NativeInstructionJournal.shared
        do {
            try await controller.validatePersistedProjectLeadProvisioning(assignment)
            guard let record = try await journal.lookup(assignment.id.uuidString),
                  record.receipt.authorizationScope == ProjectLeadAssignment.instructionScope,
                  record.receipt.launchState == .bound,
                  record.receipt.target.sessionID == assignment.provisioningSessionID,
                  let session = workspaceSessions.first(where: { $0.id == assignment.provisioningSessionID }),
                  session.threadID?.isEmpty == false, Self.plannedWorkerMatches(record.receipt, session: session),
                  session.effectiveHistoryAccountID == record.receipt.target.accountID else { return }
            let before = await nativeInstructionTarget(session)
            guard Self.matchesNativeTarget(record.receipt, actual: before),
                  try await journal.lookup(record.receipt.intentID)?.receipt == record.receipt else { return }
            let after = await nativeInstructionTarget(session)
            guard before == after, Self.matchesNativeTarget(record.receipt, actual: after) else { return }
            // Binding metadata grants no input or Goal mutation; its live effect authority is separate.
            _ = try await bindAutomaticProjectLead(session, assignment: assignment)
            CockpitSessionRoles.shared.set(.init(name: "Projekt-Lead", color: .purple), for: session.id)
        } catch {
            // Unknown/missing/stale evidence retains this same responsibility and its reserved SID.
        }
    }
}
