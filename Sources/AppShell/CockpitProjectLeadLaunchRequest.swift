import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI

extension CockpitRootView {
    /// A concrete user/device request may create the first original. Startup never calls this with a prompt.
    func sendAutomaticProjectLeadRequest(
        _ text: String, projectID: ProjectID, requestID: UUID, execution: CockpitCompanionExecution? = nil,
        sourceIsCurrent: @escaping @MainActor @Sendable () -> Bool = { true },
    ) async -> UserInstructionOutcome {
        do {
            await untilProjectLeadInventoryIsReady(sourceIsCurrent: sourceIsCurrent)
            let project = try projectLeadRequestTarget(
                projectID, requestID: requestID, execution: execution, sourceIsCurrent: sourceIsCurrent,
            )
            if let original = try await originalAutomaticProjectLeadRequest(
                text, project: project, requestID: requestID, execution: execution,
            ) {
                return Self.automaticProjectLeadLaunchOutcome(original.receipt)
            }
            configureAutomaticProjectLeadLaunches()
            let preparation = try await prepareAutomaticProjectLead(
                for: projectID, requestID: requestID,
                inventoryIsReady: {
                    sourceIsCurrent() && automaticProjectLeadInventoryIsReady && execution?.isCurrent != false
                },
                persistLaunch: { assignment, reservation in
                    _ = try await claimAutomaticProjectLeadLaunch(
                        assignment, reservation: reservation, project: project, text: text, execution: execution,
                        sourceIsCurrent: sourceIsCurrent,
                    )
                },
            )
            guard sourceIsCurrent() else { throw ProjectLeadBindingError.invalid }
            try execution?.require()
            return try await performAutomaticProjectLeadPreparation(
                preparation, text: text, project: project, requestID: requestID, execution: execution,
            )
        } catch {
            return .failed(
                detail: "Der Projektauftrag konnte nicht gestartet werden. "
                    + "Prüfe das Projekt und sende ihn erneut, falls der Lead ihn nicht erhalten hat.",
            )
        }
    }

    /// A message read right after the app started finds the projects still loading; it waits for
    /// them, within a command's lifetime, instead of failing at once (31.10.2026, 17:29).
    func untilProjectLeadInventoryIsReady(sourceIsCurrent: @MainActor @Sendable () -> Bool) async {
        for _ in 0 ..< 120 {
            guard !automaticProjectLeadInventoryIsReady, sourceIsCurrent(), !Task.isCancelled else { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func projectLeadRequestTarget(
        _ projectID: ProjectID, requestID: UUID, execution: CockpitCompanionExecution?,
        sourceIsCurrent: @escaping @MainActor @Sendable () -> Bool,
    ) throws -> PersistedProject {
        try execution?.require()
        if let execution {
            guard execution.requiredLevel >= .steer,
                  execution.permit.authentication.requestID == requestID else {
                throw ProjectLeadBindingError.invalid
            }
        }
        guard sourceIsCurrent(), automaticProjectLeadInventoryIsReady,
              let project = projectController.listedProjects.first(where: { $0.id == projectID }) else {
            throw ProjectLeadBindingError.invalid
        }
        return project
    }

    private func performAutomaticProjectLeadPreparation(
        _ preparation: CockpitProjectLeadPreparation, text: String, project: PersistedProject,
        requestID: UUID, execution: CockpitCompanionExecution?,
    ) async throws -> UserInstructionOutcome {
        switch preparation {
        case let .bound(binding):
            // No F/B binding stands behind this request; see `sendCompanionMessage`.
            try await execution?.requireForEffect()
            return await sendProjectLeadMessage(text, binding: binding, requestID: requestID)
        case let .launch(assignment): return try await performAutomaticProjectLeadLaunch(assignment)
        case .waiting:
            guard let record = try await originalAutomaticProjectLeadRequest(
                text, project: project, requestID: requestID, execution: execution,
            ) else { throw ProjectLeadBindingError.invalid }
            // No second launch or refreshed execution authority from a pending status read.
            return Self.automaticProjectLeadLaunchOutcome(record.receipt)
        case .dormant, .unresolved: throw ProjectLeadBindingError.invalid
        }
    }

    private func claimAutomaticProjectLeadLaunch(
        _ assignment: ProjectLeadAssignment, reservation: ProjectLeadAssignment.Provisioning,
        project: PersistedProject, text: String, execution: CockpitCompanionExecution?,
        sourceIsCurrent: @escaping @MainActor @Sendable () -> Bool,
    ) async throws -> NativeInstructionRecord {
        let permit = try scopeWorkPermit(reservation.sessionID, project.id)
        try execution?.require()
        guard execution?.target == nil else { throw ProjectLeadBindingError.invalid }
        let journal = NativeInstructionJournal.shared
        if let existing = try await journal.lookup(assignment.id.uuidString) {
            try execution?.require()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try CockpitProjectLeadLaunchPayload.requireOriginalRequest(
                existing, assignment: assignment, reservation: reservation, project: project, text: text,
            )
            try CockpitAutonomousWorkerAuthority.require(existing.receipt)
            return existing
        }
        let runtime = try await projectLeadRuntime(for: project)
        try execution?.require()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        let proposed = try CockpitProjectLeadLaunchPayload.record(
            assignment: assignment, reservation: reservation, project: project, accountID: runtime.account,
            selection: runtime.selection, permissions: orchestratorWorkerPermissions(for: project.id), text: text,
            provider: runtime.provider,
        )
        let operation = CockpitAutonomousWorkerOperation(intentID: proposed.receipt.intentID) {
            guard sourceIsCurrent() else { throw ProjectLeadBindingError.invalid }
            try execution?.require()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try requireAutomaticProjectLeadOperation(
                proposed.receipt, assignment: assignment, reservation: reservation, project: project,
            )
        }
        try operation.require()
        let stored = try await journal.claim(proposed)
        try operation.require()
        // Generic worker claims may reuse a reserved SID; a permanent project assignment may not.
        guard stored.receipt.target.sessionID == assignment.provisioningSessionID else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        try CockpitAutonomousWorkerAuthority.bind(operation, preservingExisting: true)
        return stored
    }

    private func originalAutomaticProjectLeadRequest(
        _ text: String, project: PersistedProject, requestID: UUID, execution: CockpitCompanionExecution?,
    ) async throws -> NativeInstructionRecord? {
        let assignments = (orchestration?.state.settings.projectLeadAssignments ?? [])
            .filter { $0.projectID == project.id }
        guard assignments.count <= 1 else { throw ProjectLeadBindingError.invalid }
        guard let assignment = assignments.first, let reservation = assignment.provisioning,
              reservation.requestID == requestID else { return nil }
        guard let stored = try await NativeInstructionJournal.shared.lookup(assignment.id.uuidString) else {
            throw ProjectLeadBindingError.invalid
        }
        try execution?.require()
        if let target = execution?.target {
            guard target.id == stored.receipt.target.sessionID, target.projectID == project.id,
                  target.accountID == stored.receipt.target.accountID,
                  target.threadID == (stored.receipt.target.threadID ?? stored.receipt.observedThreadID) else {
                throw ProjectLeadBindingError.invalid
            }
        }
        try CockpitProjectLeadLaunchPayload.requireOriginalRequest(
            stored, assignment: assignment, reservation: reservation, project: project, text: text,
        )
        return stored
    }

    static func automaticProjectLeadLaunchOutcome(_ receipt: NativeInstructionReceipt) -> UserInstructionOutcome {
        if [.launching, .unknown].contains(receipt.launchState) {
            let candidates = CockpitProjectLeadLaunchCandidates.shared.threads[receipt.intentID] ?? []
            // A recorded refusal reason is shown with the unclear state; it was never only a log line
            // (review 6, point 3).
            let reason = receipt.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !reason.isEmpty {
                return .deliveryUnclear(receipt: receipt.receiptID, detail: reason)
            }
            return .deliveryUnclear(
                receipt: receipt.receiptID,
                detail: candidates.isEmpty
                    ? "Ursprünglicher Leadstart ungeklärt; Originalbeleg prüfen, keinen zweiten Lead starten."
                    : CockpitProjectLeadLaunchResolution.candidateDetail(candidates),
            )
        }
        return .init(receipt: receipt)
    }
}
