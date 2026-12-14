import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI

extension CockpitRootView {
    /// Uses the existing app-owned maintenance cycle, independently of model evaluation and report delivery.
    /// As upkeep it waits for a pause in scrolling (ADR 0046), a requested reinitiation included.
    func scheduleAutomaticProjectLeadAdoption() {
        guard automaticProjectLeadInventoryIsReady, !recoveryDecisionGate.holdsAutomaticWork,
              let controller = orchestration else { return }
        configureAutomaticProjectLeadLaunches()
        // Orchestration settings are persisted as one document. Serialize adoption so concurrent
        // per-project saves cannot overwrite each other; idle projects stay metadata-only.
        Self.periodic("project-lead-assignments") {
            // One tile index per pass instead of one scan of all tiles per project (perf-1981 fix 1).
            let pass = ProjectLeadPassIndex(workspaceSessions)
            ProjectLeadPassIndex.current = pass
            defer {
                if ProjectLeadPassIndex.current === pass {
                    ProjectLeadPassIndex.current = nil
                }
            }
            // Account changes can strand an old task-as-lead even after its tile stops. Retire
            // only the proven mismatched, non-lead binding before reconciling assignments.
            for project in projectController.listedProjects {
                await retireAccountMovedTaskLead(for: project)
            }
            do {
                try await controller.ensureProjectLeadAssignments(
                    for: projectController.listedProjects.map(\.id),
                )
            } catch {
                CockpitOrchestrationLog.logger.error("project-lead assignments: \(error.localizedDescription)")
            }
            // An unassigned project has no upkeep; it costs no run-loop turn (perf-1981 fix 1).
            let upkept = Self.projectsWithLeadUpkeep(projectController.listedProjects) {
                controller.projectLeadAssignmentStatus(for: $0)
            }
            await upkeepProjectLeads(upkept, controller: controller)
        }
    }

    /// One assigned project per run-loop turn; stops as soon as the inventory is no longer ready.
    private func upkeepProjectLeads(_ projects: [PersistedProject], controller: OrchestrationController) async {
        for project in projects {
            await CockpitInteractionQuiet.quietTurn() // one project per run-loop turn, not while scrolling
            guard automaticProjectLeadInventoryIsReady else { return }
            switch controller.projectLeadAssignmentStatus(for: project.id) {
            case let .dormant(assignment):
                await provisionDedicatedProjectLead(for: project, assignment: assignment)
            case .unassigned:
                continue
            case let .provisioning(assignment):
                await resumePlannedProjectLeadRequest(assignment, project: project)
                await reconcileAutomaticProjectLeadLaunch(assignment)
                await resolveUnknownProjectLeadLaunch(assignment)
            case let .bound(binding):
                await keepProjectLeadUsable(binding, project: project)
            case .unresolved: break
            }
        }
    }

    var automaticProjectLeadInventoryIsReady: Bool {
        isPrimaryWindow && !CockpitRunningSessionMemory.isTerminating
            && didBootstrapWorkspace
            && persistenceController.didRestore && persistenceController.restoreFailure == nil
            && !projectController.isLoading
    }

    /// Active project work receives one separate coordinator. Normal roots remain normal task
    /// sessions: they are never adopted, stopped, renamed, resumed or given a new Goal here.
    private func provisionDedicatedProjectLead(
        for project: PersistedProject, assignment: ProjectLeadAssignment,
    ) async {
        guard Self.shouldProvisionDedicatedProjectLead(
            status: orchestration?.projectLeadAssignmentStatus(for: project.id),
            hasLiveProjectWork: hasLiveProjectWork(in: project.id),
        ), let controller = orchestration else { return }
        var claimedHere = false
        do {
            let start = try await dedicatedProjectLeadStart(
                project: project, assignment: assignment, controller: controller,
            )
            try start.operation.require()
            let journal = NativeInstructionJournal.shared
            guard try await journal.lookup(assignment.id.uuidString) == nil else { return }
            let stored = try await journal.claim(start.proposed)
            try start.operation.require()
            let claimed = try await controller.claimProjectLeadProvisioning(
                assignment,
                requestID: start.reservation.requestID,
            ) {
                try start.operation.require()
            }
            claimedHere = true
            try CockpitAutonomousWorkerAuthority.bind(start.operation, preservingExisting: true)
            guard stored.receipt.intentID == claimed.id.uuidString else { throw ProjectLeadBindingError.invalid }
            _ = try await performAutomaticProjectLeadLaunch(claimed)
        } catch {
            logDedicatedProjectLeadFailure(error, project: project.id, claimedHere: claimedHere, controller: controller)
        }
    }

    private func logDedicatedProjectLeadFailure(
        _ error: Error, project: ProjectID, claimedHere: Bool, controller: OrchestrationController,
    ) {
        let failure = error as NSError
        let projectID = project.rawValue.uuidString
        let detail = "\(failure.domain)/\(failure.code)"
        let claimedElsewhere = switch controller.projectLeadAssignmentStatus(for: project) {
        case .provisioning, .bound: !claimedHere
        default: false
        }
        guard !claimedElsewhere else {
            // A concurrent explicit lead request claimed this assignment first; it launches the lead.
            let reason = "claimed by another request \(detail)"
            CockpitOrchestrationLog.logger.notice(
                "dedicated project lead \(projectID, privacy: .public): \(reason, privacy: .public)",
            )
            return
        }
        CockpitOrchestrationLog.logger.error(
            "dedicated project lead \(projectID, privacy: .public): \(detail, privacy: .public)",
        )
    }

    private func dedicatedProjectLeadStart(
        project: PersistedProject,
        assignment: ProjectLeadAssignment,
        controller: OrchestrationController,
    ) async throws -> (
        reservation: ProjectLeadAssignment.Provisioning,
        proposed: NativeInstructionRecord,
        operation: CockpitAutonomousWorkerOperation,
    ) {
        let reservation = ProjectLeadAssignment.Provisioning(
            requestID: UUID(),
            sessionID: assignment.provisioningSessionID,
        )
        let permit = try scopeWorkPermit(reservation.sessionID, project.id)
        let runtime = try await projectLeadRuntime(for: project)
        let proposed = try CockpitProjectLeadLaunchPayload.record(
            assignment: assignment, reservation: reservation, project: project, accountID: runtime.account,
            selection: runtime.selection, permissions: orchestratorWorkerPermissions(for: project.id),
            text: Self.monitorRequest(for: project), provider: runtime.provider, sender: .orchestrator,
        )
        let operation = CockpitAutonomousWorkerOperation(intentID: proposed.receipt.intentID) {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard Self.shouldProvisionDedicatedProjectLead(
                status: controller.projectLeadAssignmentStatus(for: project.id),
                hasLiveProjectWork: hasLiveProjectWork(in: project.id),
            ) else { throw ProjectLeadBindingError.invalid }
            try requireAutomaticProjectLeadOperation(
                proposed.receipt, assignment: assignment, reservation: reservation, project: project,
            )
        }
        return (reservation, proposed, operation)
    }

    static func projectsWithLeadUpkeep(
        _ projects: [PersistedProject], status: (ProjectID) -> ProjectLeadAssignmentStatus,
    ) -> [PersistedProject] {
        projects.filter { status($0.id) != .unassigned }
    }

    func hasLiveProjectWork(in projectID: ProjectID) -> Bool {
        let isLive = { (session: WorkspaceSession) in
            !scopeStopped(session) && runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true
        }
        if let pass = ProjectLeadPassIndex.current {
            return pass.sessions(in: projectID, live: workspaceSessions).contains(where: isLive)
        }
        return workspaceSessions.contains { $0.projectID == projectID && isLive($0) }
    }

    /// Older builds could bind a normal task root as its project's lead. After that root changed
    /// accounts, the binding points at neither a usable lead nor a dormant assignment. Retire only
    /// this proven mismatch; the original task session, history and Goal remain intact.
    private func retireAccountMovedTaskLead(for project: PersistedProject) async {
        guard let controller = orchestration,
              case let .bound(binding) = controller.projectLeadAssignmentStatus(for: project.id),
              accountMovedTaskLead(binding) else { return }
        do {
            try await controller.retireObsoleteProjectLead(binding) {
                guard accountMovedTaskLead(binding) else { throw ProjectLeadBindingError.invalid }
            }
        } catch {
            let projectID = project.id.rawValue.uuidString
            let detail = error.localizedDescription
            CockpitOrchestrationLog.logger.error(
                "project lead repair \(projectID, privacy: .public): \(detail, privacy: .public)",
            )
        }
    }

    private func accountMovedTaskLead(_ binding: ProjectLeadBinding) -> Bool {
        let candidates = ProjectLeadPassIndex.current?.sessions(withID: binding.sessionID, live: workspaceSessions)
            ?? workspaceSessions.filter { $0.id == binding.sessionID }
        guard candidates.count == 1, let session = candidates.first,
              session.projectID == binding.projectID, session.accountID != binding.accountID,
              session.effectiveHistoryAccountID == binding.historyAccountID,
              session.threadID == binding.threadID,
              !Self.isExplicitProjectLeadRole(CockpitSessionRoles.shared.roles[session.id]?.name ?? "")
        else { return false }
        return !NativeInstructionJournal.shared.records.values.contains {
            $0.receipt.projectLead == binding && ($0.receipt.phase == .waiting || $0.receipt.phase == .sending)
        }
    }

    static func shouldProvisionDedicatedProjectLead(
        status: ProjectLeadAssignmentStatus?, hasLiveProjectWork: Bool,
    ) -> Bool {
        guard hasLiveProjectWork, case .dormant = status else { return false }
        return true
    }

    nonisolated static func monitorRequest(for _: PersistedProject) -> String {
        "Projektarbeit läuft bereits. Übernimm ausschließlich Koordination, Delegation, "
            + "Rückgaben und den Abschluss; bearbeite Projektdateien nicht selbst."
    }

    static func isExplicitProjectLeadRole(_ name: String) -> Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) == "projekt-lead"
    }

    /// Only a journaled, definitely unstarted first user request can continue after a restart.
    /// An old lead-only bootstrap or an uncertain launch has no automatic replay authority.
    private func resumePlannedProjectLeadRequest(
        _ assignment: ProjectLeadAssignment, project: PersistedProject,
    ) async {
        guard let reservation = assignment.provisioning,
              reservation.requestID != assignment.id,
              let controller = orchestration else {
            return
        }
        do {
            try await controller.validatePersistedProjectLeadProvisioning(assignment)
            guard let record = try await NativeInstructionJournal.shared.lookup(assignment.id.uuidString),
                  Self.resumablePlannedProjectLeadRequest(
                      record, assignment: assignment, reservation: reservation, project: project,
                  ), record.senderIdentifier != SessionInputSender.orchestrator.rawValue
                  || hasLiveProjectWork(in: project.id) else { return }
            let permit = try scopeWorkPermit(reservation.sessionID, project.id)
            let operation = CockpitAutonomousWorkerOperation(intentID: record.receipt.intentID) {
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                guard record.senderIdentifier != SessionInputSender.orchestrator.rawValue
                    || hasLiveProjectWork(in: project.id) else { throw ProjectLeadBindingError.invalid }
                try requireAutomaticProjectLeadOperation(
                    record.receipt, assignment: assignment, reservation: reservation, project: project,
                )
            }
            try operation.require()
            try CockpitAutonomousWorkerAuthority.bind(operation, preservingExisting: true)
            _ = try await performAutomaticProjectLeadLaunch(assignment)
        } catch {
            // The same original remains pending; no replacement session or Goal is created.
        }
    }

    static func resumablePlannedProjectLeadRequest(
        _ record: NativeInstructionRecord, assignment: ProjectLeadAssignment,
        reservation: ProjectLeadAssignment.Provisioning, project: PersistedProject,
    ) -> Bool {
        let receipt = record.receipt
        guard reservation.requestID != assignment.id, assignment.projectID == project.id,
              reservation.sessionID == assignment.provisioningSessionID,
              receipt.launchState == .planned, receipt.phase == .waiting,
              receipt.authorizationScope == ProjectLeadAssignment.instructionScope,
              receipt.authorizationID == assignment.id.uuidString,
              receipt.intentID == assignment.id.uuidString,
              receipt.target.sessionID == reservation.sessionID,
              receipt.target.projectID == project.id,
              ProjectLeadLaunchOrigin.allows(record.senderIdentifier),
              let plan = receipt.launchPlan,
              plan.handoffID == assignment.id.uuidString,
              plan.workingDirectory == project.canonicalPath,
              plan.requestedGoalDigest != nil || CockpitProjectLeadLaunchPayload.isGoalFreeBootstrap(record)
        else { return false }
        return receipt.payloadDigest == nativeInstructionPayloadDigest(
            payloadIdentity: plan.contractDigest, text: record.text,
        )
    }
}
