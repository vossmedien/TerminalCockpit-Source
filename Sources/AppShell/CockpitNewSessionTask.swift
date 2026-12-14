import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

@MainActor
enum CockpitNewSessionBackground {
    static var active = Set<UUID>()
}

extension CockpitRootView {
    func admitNewSessionTask(
        _ task: String, projectID: ProjectID, provider: String?, accountID: AccountID?, requestID: UUID,
        execution: CockpitCompanionExecution? = nil, planStart: SessionPlanStart = .automatic,
        agentMode: NativeAgentMode? = nil, skipInterview: Bool? = nil,
    ) async throws -> String {
        guard let project = projectController.listedProjects.first(where: { $0.id == projectID }),
              project.kind != .chats, orchestration != nil else {
            throw NewSessionTaskRequest.Failure.wrongProject
        }
        _ = try CockpitScopeStopLatch.shared.requireWorkAllowed(session: nil, project: project.id)
        try await execution?.requireForEffect()
        let staged = CockpitSessionAgentModes.shared.takeDraftMode(requestID: requestID)
        let resolvedMode = agentMode ?? staged?.mode ?? (planStart == .plan ? .plan : .standard)
        let resolvedSkip = skipInterview ?? staged?.skipInterview ?? false
        let effectivePlan = resolvedMode == .plan ? .plan : planStart
        let intent = OrchestrationChatMessage.SessionStart(
            projectID: project.id, projectName: project.name, projectPath: project.canonicalPath,
            provider: NewSessionTaskRequest.fixedProvider(provider), accountID: accountID,
            requiresLiveCompanionAuthorization: execution != nil, planStart: effectivePlan,
            agentMode: resolvedMode, skipInterview: resolvedSkip,
        )
        try await admitNewSessionIntent(task, requestID: requestID, intent: intent, execution: execution)
        return "Aufgabe dauerhaft aufgenommen; Sessionstart läuft im Hintergrund."
    }

    /// Task-first and manual starts share this durable intake; only a queued intake reaches the runner.
    func admitNewSessionIntent(
        _ task: String, requestID: UUID, intent: OrchestrationChatMessage.SessionStart,
        execution: CockpitCompanionExecution? = nil,
    ) async throws {
        guard let controller = orchestration else {
            throw NewSessionTaskSubmissionFailure(
                message: "Der Orchestrator ist nicht verfügbar. Die Aufgabe bleibt im Entwurf.", canAmend: true,
            )
        }
        CockpitNewSessionBackground.active.insert(requestID)
        defer { CockpitNewSessionBackground.active.remove(requestID); startQueuedNewSessions() }
        do {
            try await controller.admitSessionStart(task, id: requestID, intent: intent)
            if let execution {
                try await execution.requireForEffect()
                try CockpitCompanionExecutionRegistry.bind(
                    execution.workerExecution,
                    to: newSessionLaunchIntent(requestID),
                )
            }
        } catch {
            if let original = controller.sessionStartRequest(requestID), original.text == task,
               let intake = original.sessionStart, intake.matchesIntent(intent), intake.attemptID == nil,
               [.admitting, .queued].contains(intake.phase) {
                try? await controller.updateSessionStart(
                    requestID, phase: .failed, detail: "Aufnahme nicht bestätigt: " + error.localizedDescription,
                )
            }
            throw NewSessionTaskSubmissionFailure(message: error.localizedDescription, canAmend: false)
        }
    }

    func runNewSessionBackground(_ id: UUID) async {
        defer {
            CockpitNewSessionBackground.active.remove(id)
            Task { await reconcileNewSessionBackground() }
        }
        guard let controller = orchestration, let original = controller.sessionStartRequest(id),
              let intake = original.sessionStart else { return }
        let attempt = UUID()
        do {
            let execution = try newSessionBackgroundExecution(id, intake: intake)
            try await execution?.requireForEffect()
            guard try await controller.beginSessionStart(id, attemptID: attempt) else { return }
            if let manual = intake.manual {
                let result = try await runManualNewSessionTask(original.text, id: id, intake: intake, manual: manual)
                try await controller.updateSessionStart(id, phase: .succeeded, expectedAttempt: attempt, detail: result)
                return
            }
            guard projectController.listedProjects.contains(where: {
                $0.id == intake.projectID && $0.canonicalPath == intake.projectPath
            }) else { throw NewSessionTaskRequest.Failure.wrongProject }
            let result = try await submitNewSessionTask(
                original.text, projectID: intake.projectID, provider: intake.provider, accountID: intake.accountID,
                requestID: id, execution: execution, assessmentID: attempt, planStart: intake.effectivePlanStart,
                agentMode: intake.effectiveAgentMode, skipInterview: intake.effectiveSkipInterview,
            )
            try await controller.updateSessionStart(id, phase: .waiting, expectedAttempt: attempt, detail: result)
        } catch {
            await recordSessionStartFailure(
                id, intake: intake, attempt: attempt, controller: controller, error: error,
            )
        }
    }

    private func recordSessionStartFailure(
        _ id: UUID, intake: OrchestrationChatMessage.SessionStart, attempt: UUID,
        controller: OrchestrationController, error: Error,
    ) async {
        guard let current = controller.sessionStartRequest(id)?.sessionStart,
              current == intake || current.attemptID == attempt else { return }
        let unsent: Bool
        if intake.manual != nil {
            unsent = !workspaceSessions.contains { $0.id == SessionID(rawValue: id) }
        } else {
            do { unsent = try await NativeInstructionJournal.shared.lookup(newSessionLaunchIntent(id)) == nil }
            catch { unsent = false }
        }
        guard controller.sessionStartRequest(id)?.sessionStart == current else { return }
        try? await controller.updateSessionStart(
            id, phase: unsent ? .failed : .unknown, expectedAttempt: current.attemptID,
            detail: error.localizedDescription,
        )
    }

    func newSessionLaunchIntent(_ id: UUID) -> String {
        "worker-handoff:new-session-" + id.uuidString.lowercased()
    }

    func newSessionBackgroundExecution(
        _ id: UUID, intake: OrchestrationChatMessage.SessionStart,
    ) throws -> CockpitCompanionExecution? {
        guard intake.requiresLiveCompanionAuthorization == true else { return nil }
        guard let execution = CockpitCompanionExecutionRegistry.operation(for: newSessionLaunchIntent(id)) else {
            throw NativeControlError("Die Gerätefreigabe für diesen Auftrag fehlt; der Start bleibt angehalten.")
        }
        try execution.require()
        return execution
    }

    /// The compact Mac sheet and the authenticated phone command share the native coordinator path.
    func submitNewSessionTask(
        _ task: String, projectID: ProjectID, provider: String?, accountID: AccountID? = nil, requestID: UUID,
        execution: CockpitCompanionExecution? = nil,
        assessmentID: UUID? = nil, planStart: SessionPlanStart = .automatic,
        agentMode: NativeAgentMode? = nil, skipInterview: Bool? = nil,
    ) async throws -> String {
        let effectiveMode = agentMode ?? (planStart == .plan ? .plan : .standard)
        let effectivePlan = effectiveMode == .plan ? .plan : planStart
        let effectiveSkip = skipInterview ?? false
        if effectiveMode != .standard || effectiveSkip {
            CockpitSessionAgentModes.shared.stageDraftMode(
                requestID: requestID, mode: effectiveMode, skipInterview: effectiveSkip,
            )
        }
        guard let project = projectController.listedProjects.first(where: { $0.id == projectID }),
              project.kind != .chats else { throw NewSessionTaskRequest.Failure.wrongProject }
        let permit = try CockpitScopeStopLatch.shared.requireWorkAllowed(session: nil, project: project.id)
        let authorize = newSessionTaskAuthorization(
            project: project, permit: permit, execution: execution,
            requestID: requestID, assessmentID: assessmentID ?? requestID,
        )
        try await authorize()
        // An earlier launch of this intent is reconciled before any fresh admission can fail and
        // unlock a new submission ID (a second session while the first is still unresolved).
        if let receipt = try await existingNewSessionTaskReceipt(
            requestID, projectID: project.id, task: task, provider: provider, accountID: accountID,
        ) {
            return receipt
        }
        let request = try await newSessionTaskRequest(
            task, project: project, provider: provider, accountID: accountID, requestID: requestID,
            planStart: effectivePlan, mode: (effectiveMode, effectiveSkip),
        )
        let controller = try newSessionTaskController()
        let assessmentID = assessmentID ?? request.id
        // A fixed Codex coordinator may be out of control quota while an independently admitted
        // Claude (or another Codex) candidate can still make this one task-first selection. The
        // assessment remains ephemeral; it must not transfer the coordinator's account, history,
        // goal or thread merely to start a worker.
        if let automatic = try await submitAutomaticNewSessionTask(
            request, controller: controller, assessmentID: assessmentID, authorize: authorize, execution: execution,
        ) {
            return automatic
        }
        return try await submitCoordinatedNewSessionTask(
            request, controller: controller, assessmentID: assessmentID, authorize: authorize, execution: execution,
        )
    }

    private func newSessionTaskRequest(
        _ task: String, project: PersistedProject, provider: String?, accountID: AccountID?, requestID: UUID,
        planStart: SessionPlanStart,
        mode: (agentMode: NativeAgentMode, skipInterview: Bool) = (NativeAgentMode.standard, false),
    ) async throws -> NewSessionTaskRequest {
        // A retry of the same intent re-sends the identical assessment; changing quota words would
        // otherwise make it a conflicting request. Launch admission is re-checked separately.
        let offered = if provider != nil {
            (candidates: [NewSessionTaskRequest.Candidate](), unavailable: [String]())
        } else if let cached = CockpitNewSessionTaskOffers.offered[requestID] {
            cached
        } else {
            await newSessionTaskCandidates(projectID: project.id, provider: provider, accountID: accountID)
        }
        let request: NewSessionTaskRequest
        do {
            request = try NewSessionTaskRequest(
                id: requestID, projectID: project.id, projectName: project.name,
                projectPath: project.canonicalPath, provider: provider, task: task, accountID: accountID,
                candidates: offered.candidates, unavailable: offered.unavailable, planStart: planStart,
                agentMode: mode.agentMode == .standard ? nil : mode.agentMode,
                skipInterview: mode.skipInterview,
            )
        } catch let failure as NewSessionTaskRequest.Failure {
            // Nothing was assessed or launched; the draft stays and may be sent again.
            throw NewSessionTaskSubmissionFailure(message: failure.localizedDescription, canAmend: true)
        }
        if request.isAutomatic {
            CockpitNewSessionTaskOffers.offered[requestID] = offered
        }
        return request
    }

    private func newSessionTaskController() throws -> OrchestrationController {
        guard let controller = orchestration, controller.state.settings.enabled, !controller.isPaused else {
            throw NewSessionTaskSubmissionFailure(
                message: "Der Orchestrator ist nicht verfügbar. Die Aufgabe bleibt im Entwurf.", canAmend: true,
            )
        }
        return controller
    }

    func newSessionTaskFailure(
        _ request: NewSessionTaskRequest, result: OrchestratorActionReceipt?, response: String?, notice: String?,
    ) async -> NewSessionTaskSubmissionFailure {
        let hadNoPlan: Bool
        do {
            hadNoPlan = try await NativeInstructionJournal.shared.lookup("worker-handoff:new-session-"
                + request.id.uuidString.lowercased()) == nil
        } catch { hadNoPlan = false }
        // A completed assessment without a native plan had no session launch effect. Unknown stays bound.
        return .init(
            message: result?.text ?? response ?? notice
                ?? "Kein Sessionstart bestätigt. Die Aufgabe bleibt im Entwurf.",
            canAmend: response != nil && hadNoPlan,
        )
    }

    private func newSessionTaskAuthorization(
        project: PersistedProject, permit: CockpitGlobalStopPermit, execution: CockpitCompanionExecution?,
        requestID: UUID, assessmentID: UUID,
    ) -> @Sendable () async throws -> Void {
        {
            try await execution?.authorize()
            try await MainActor.run {
                try orchestration?.requireSessionStartAttempt(requestID, assessmentID)
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                try CockpitScopeStopLatch.shared.requireAllowed(session: nil, project: project.id)
                guard projectController.listedProjects.contains(where: {
                    $0.id == project.id && $0.canonicalPath == project.canonicalPath
                }) else { throw NewSessionTaskRequest.Failure.wrongProject }
            }
        }
    }

    private func existingNewSessionTaskReceipt(
        _ id: UUID, projectID: ProjectID, task: String, provider: String?, accountID: AccountID?,
    ) async throws -> String? {
        guard let existing = try await NativeInstructionJournal.shared.lookup("worker-handoff:new-session-"
            + id.uuidString.lowercased()) else { return nil }
        let fixedProvider = NewSessionTaskRequest.fixedProvider(provider)
        guard existing.receipt.target.projectID == projectID,
              existing.receipt.launchPlan?.requestedGoalDigest == Self.nativeInstructionPayloadDigest(
                  payloadIdentity: "worker-goal/v1", text: normalizedWorkerGoal(task) ?? task,
              ),
              fixedProvider.map({ existing.receipt.launchPlan?.providerIdentifier == $0 }) ?? true,
              accountID.map({ existing.receipt.target.accountID == $0 }) ?? true
        else { throw NativeInstructionJournal.conflict(at: #fileID, line: #line) }
        let status = Self.workerHandoffStatus(existing.receipt)
        guard existing.receipt.launchState == .bound else {
            throw NativeControlError(status + " Bestehenden Start abgleichen; keine zweite Session angelegt.")
        }
        return status
    }
}
