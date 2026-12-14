import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI

extension CockpitRootView {
    func configureAutomaticProjectLeadLaunches() {
        configureNativeInstructionAuthorization(namespace: ProjectLeadAssignment.instructionScope) { receipt in
            if let device = forwardedDeviceCopyReadiness(receipt) {
                return device
            }
            do {
                try CockpitAutonomousWorkerAuthority.require(receipt)
                guard receipt.launchState == .bound,
                      let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
                      Self.plannedWorkerMatches(receipt, session: session) else {
                    return .wait("Die ursprüngliche Projekt-Lead-Verbindung ist noch offen.")
                }
                return .ready
            } catch { return .wait("Die ursprüngliche Startfreigabe fehlt oder gilt nicht mehr; nichts gesendet.") }
        }
    }

    /// Captured by the existing live authority registry, and checked synchronously at every native effect.
    func requireAutomaticProjectLeadOperation(
        _ receipt: NativeInstructionReceipt, assignment: ProjectLeadAssignment,
        reservation: ProjectLeadAssignment.Provisioning, project: PersistedProject,
    ) throws {
        guard automaticProjectLeadInventoryIsReady, let controller = orchestration,
              let plan = receipt.launchPlan, plan.handoffID == assignment.id.uuidString,
              receipt.authorizationScope == ProjectLeadAssignment.instructionScope,
              receipt.authorizationID == receipt.intentID, receipt.intentID == assignment.id.uuidString,
              receipt.target.sessionID == reservation.sessionID,
              receipt.target.projectID == assignment.projectID, assignment.projectID == project.id,
              projectController.listedProjects.filter({ $0.id == project.id }) == [project],
              projectController.isReachable(project), plan.workingDirectory == project.canonicalPath,
              try plan.permissions == orchestratorWorkerPermissions(
                  for: project.id, sessionID: receipt.target.sessionID,
                  provider: WorkerProvider.requested(plan.providerIdentifier),
              ) else {
            throw ProjectLeadBindingError.invalid
        }
        try requireAutomaticProjectLeadClaim(
            receipt,
            assignment: assignment,
            reservation: reservation,
            controller: controller,
        )
        try CockpitScopeStopLatch.shared.requireAllowed(session: reservation.sessionID, project: project.id)
        guard !CockpitScopeStopCenter.shared.blocksRestore(session: reservation.sessionID, project: project.id)
        else { throw ProjectLeadBindingError.invalid }
        _ = try selectedWorkerAccount(
            WorkerProvider.requested(plan.providerIdentifier), preferring: nil, explicit: receipt.target.accountID,
            excluding: reservation.sessionID,
        )
        if let session = workspaceSessions.first(where: { $0.id == reservation.sessionID }) {
            guard Self.plannedWorkerMatches(receipt, session: session),
                  session.effectiveHistoryAccountID == receipt.target.accountID else {
                throw ProjectLeadBindingError.invalid
            }
        }
    }

    private func requireAutomaticProjectLeadClaim(
        _ receipt: NativeInstructionReceipt, assignment: ProjectLeadAssignment,
        reservation: ProjectLeadAssignment.Provisioning, controller: OrchestrationController,
    ) throws {
        let claimed = ProjectLeadAssignment(
            id: assignment.id, projectID: assignment.projectID, provisioning: reservation,
        )
        switch controller.projectLeadAssignmentStatus(for: assignment.projectID) {
        case let .dormant(current):
            guard current == assignment else { throw ProjectLeadBindingError.invalid }
        case let .provisioning(current):
            guard current == claimed else { throw ProjectLeadBindingError.invalid }
        case let .bound(binding):
            guard binding.id == assignment.id, binding.sessionID == reservation.sessionID,
                  binding.accountID == receipt.target.accountID, projectLeadSession(binding) != nil,
                  (controller.state.settings.projectLeadAssignments ?? [])
                  .filter({ $0.projectID == assignment.projectID })
                  == [claimed] else { throw ProjectLeadBindingError.invalid }
        case .unassigned, .unresolved: throw ProjectLeadBindingError.invalid
        }
    }
}
