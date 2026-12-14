import AutomationDomain
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import SchedulingFeature

extension CockpitRootView {
    func scheduledWorkerReadiness(_ action: ScheduledAction, _ run: ScheduledRun) -> ScheduledReadiness {
        guard case let .project(id) = action.target,
              let project = projectController.listedProjects.first(where: { $0.id == id }),
              projectController.isReachable(project) else {
            return .reject("Das gespeicherte Zielprojekt ist nicht mehr erreichbar.")
        }
        do {
            _ = try scheduledWorkerChoice(action)
            if CockpitOrchestratorWorkers.all()[CockpitScheduledWorkSpecification.delegationID(for: run)] != nil {
                _ = try scheduledWorkerSession(action, run)
            }
            return .ready
        } catch { return .wait("Der gebundene Worker oder sein Ausführungsaccount ist noch nicht verfügbar.") }
    }

    func deliverScheduledWorker(_ action: ScheduledAction, _ run: ScheduledRun) async -> ScheduledDelivery {
        do {
            if let existing = try await NativeInstructionJournal.shared.lookup(run.id) {
                return CockpitScheduledWorkerLaunch.delivery(existing.receipt)
            }
            let delegation = CockpitScheduledWorkSpecification.delegationID(for: run)
            guard CockpitOrchestratorWorkers.all()[delegation] == nil else {
                return .unknown("Bestehender Worker ohne Startbeleg; kein Zweitstart oder Versand.")
            }
            guard case let .project(projectID) = action.target,
                  let project = projectController.listedProjects.first(where: { $0.id == projectID }) else {
                return .failed("Der Auftrag hat kein eindeutiges Zielprojekt.")
            }
            let choice = try scheduledWorkerChoice(action)
            let start = try OrchestratorAction(
                kind: .startSession, project: projectID.rawValue.uuidString, provider: choice.provider.rawValue,
                goal: CockpitScheduledWorkerPayload.goal(for: run), worktree: true, role: "Zeitplan",
                model: action.execution.model, reasoning: action.execution.reasoningEffort,
            )
            let receipt = try await launchScheduledWorker(
                start, run: run, project: project, provider: choice.provider, accountID: choice.accountID,
                support: CockpitScheduledWorkerLaunch.support,
            )
            return CockpitScheduledWorkerLaunch.delivery(receipt)
        } catch {
            return .unknown("Workerstart oder Versandabsicht ist nicht bestätigt; keine automatische Wiederholung.")
        }
    }

    func scheduledWorkerAuthorization(
        _ action: ScheduledAction, _ run: ScheduledRun, _ receipt: NativeInstructionReceipt,
    ) async -> NativeInstructionReadiness {
        do {
            let session = try scheduledWorkerSession(action, run)
            guard session.id == receipt.target.sessionID, session.accountID == receipt.target.accountID,
                  session.projectID == receipt.target.projectID else {
                return .reject("Der Versandbeleg gehört nicht zum gebundenen Projektworker.")
            }
            switch await scheduledSessionReadiness(
                session, action: action, awaitingSubmission: receipt.phase == .sending,
                permitsProvisionalThread: receipt.target.threadID == nil,
            ) {
            case .ready: return .ready
            case let .wait(reason): return .wait(reason)
            case let .reject(reason): return .reject(reason)
            }
        } catch { return .wait("Die bestehende Workerbindung konnte noch nicht geprüft werden.") }
    }

    func scheduledWorkerSession(_ action: ScheduledAction, _ run: ScheduledRun) throws -> WorkspaceSession {
        let delegation = CockpitScheduledWorkSpecification.delegationID(for: run)
        guard case let .project(projectID) = action.target,
              let worker = CockpitOrchestratorWorkers.all()[delegation],
              let tile = worker.tile,
              worker.startedAt.map({ $0 >= run.claimedAt }) == true,
              let session = workspaceSessions.first(where: { $0.id.rawValue == tile }),
              session.projectID == projectID, session.path == worker.worktree,
              automationProvider(for: session.accountID) == worker.provider,
              action.execution.accountID.map({ $0 == session.accountID }) ?? true,
              action.execution.provider.map({ $0 == worker.provider }) ?? true else {
            throw NativeControlError("Die ursprüngliche Workerbindung ist nicht verfügbar.")
        }
        return session
    }

    private func scheduledWorkerChoice(_ action: ScheduledAction) throws
        -> (provider: WorkerProvider, accountID: AccountID) {
        let settings = orchestration?.state.settings
        let configuredAccount = action.execution.accountID ?? settings?.orchestratorAccountID
        let providerName = WorkerModelCompatibility.scheduledProvider(
            explicit: action.execution.provider,
            accountProvider: action.execution.accountID.map { automationProvider(for: $0) },
            model: action.execution.model,
            coordinator: settings?.modelStrategy.selection?.effectiveProvider,
            orchestratorAccountProvider: settings?.orchestratorAccountID.map { automationProvider(for: $0) },
        )
        guard let provider = WorkerProvider(rawValue: providerName) else {
            throw NativeControlError("Der gewählte Anbieter unterstützt keinen bestehenden Workerstart.")
        }
        let preferred = action.execution.accountID
            ?? configuredAccount.flatMap { automationProvider(for: $0) == providerName ? $0 : nil }
        return try (provider, selectedWorkerAccount(provider, preferring: nil, explicit: preferred))
    }

    func rememberScheduledWorker(_ receipt: NativeInstructionReceipt, delegation: String, run: ScheduledRun) throws {
        guard let plan = receipt.launchPlan, let started = receipt.launchBeganAt else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        var worker = OrchestratorWorker(
            provider: plan.providerIdentifier, worktree: plan.workingDirectory, branch: plan.branch,
            tile: receipt.target.sessionID, startedAt: started,
        )
        worker.handoff = try .init(intentID: receipt.intentID, goal: CockpitScheduledWorkerPayload.goal(for: run))
        // Called only by perform's new durable launch claim; an existing binding keeps its provenance.
        if let existing = CockpitOrchestratorWorkers.all()[delegation] {
            worker.retainsPendingReportHistory = existing.retainsPendingReportHistory
        } else {
            worker.retainsPendingReportHistory = true
        }
        if let existing = CockpitOrchestratorWorkers.all()[delegation], existing != worker {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        CockpitOrchestratorWorkers.remember(worker, delegation: delegation)
    }

    func queueScheduledWorker(
        _ receipt: NativeInstructionReceipt, project: PersistedProject, permit: CockpitGlobalStopPermit,
    ) async throws {
        guard let record = try await NativeInstructionJournal.shared.lookup(receipt.intentID),
              record.receipt == receipt,
              let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
              Self.plannedWorkerMatches(receipt, session: session), projectController.isReachable(project) else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try CockpitScopeStopLatch.shared.requireAllowed(session: nil, project: project.id)
        try CockpitAccountWorkReserve.shared.requireWork(receipt.target.accountID)
        CockpitWorkerLinks.shared.queueNativeInstruction(record)
    }
}
