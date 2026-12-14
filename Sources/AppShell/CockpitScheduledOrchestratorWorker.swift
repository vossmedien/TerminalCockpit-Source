import AutomationDomain
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    func bindWorkerReceiptAuthorization(
        _ receipt: inout NativeInstructionReceipt, companion: CockpitCompanionExecution?,
        autonomous: CockpitAutonomousWorkerOperation?, scheduledRun: ScheduledRun?,
    ) throws {
        if let autonomous {
            guard autonomous.intentID == receipt.intentID, companion == nil else {
                throw OrchestrationError.permissionChanged
            }
            receipt.authorizationScope = "autonomous-worker"
        }
        if companion != nil {
            receipt.authorizationScope = CockpitCompanionQueuedInstructions.workerScope
        }
        if let scheduledRun {
            guard companion == nil, autonomous == nil else { throw OrchestrationError.permissionChanged }
            receipt.authorizationID = scheduledRun.id
            receipt.authorizationScope = ScheduledOrchestratorInstruction.authorizationScope
            try requireScheduledWorkerBinding(receipt, run: scheduledRun)
        }
    }

    func requireScheduledWorkerBinding(_ receipt: NativeInstructionReceipt, run: ScheduledRun?) throws {
        guard let run else {
            guard receipt.authorizationScope != ScheduledOrchestratorInstruction.authorizationScope else {
                throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
            }
            return
        }
        guard receipt.launchPlan != nil, ScheduledOrchestratorInstruction.owns(receipt, run: run) else {
            throw NativeInstructionJournal.conflict(at: #fileID, line: #line)
        }
    }

    /// The original persisted child, rather than an in-memory dispatch callback, grants later launch/input.
    func requireScheduledWorkerExecution(_ receipt: NativeInstructionReceipt) async throws {
        guard receipt.authorizationScope == ScheduledOrchestratorInstruction.authorizationScope else { return }
        let journal = NativeInstructionJournal.shared
        guard let record = try await journal.lookup(receipt.intentID), let automation,
              record.receipt.receiptID == receipt.receiptID, record.receipt.target == receipt.target,
              record.receipt.launchPlan == receipt.launchPlan,
              record.receipt.authorizationID == receipt.authorizationID,
              record.receipt.authorizationScope == receipt.authorizationScope else { throw SessionInputNotReady() }
        switch await automation.scheduleAuthorization.readiness(for: record.receipt) {
        case .ready: try requireScheduledInstructionPolicy(record.receipt)
        case .wait: throw SessionInputNotReady()
        case .reject: throw SessionInputNotWanted()
        }
    }

    func scheduledWorkerInstructionReadiness(_ receipt: NativeInstructionReceipt) -> NativeInstructionReadiness {
        do { try requireScheduledInstructionPolicy(receipt) }
        catch { return .wait("Die geplante Workerfreigabe ist derzeit angehalten.") }
        guard let plan = receipt.launchPlan, [.planned, .launching].contains(receipt.launchState),
              workspaceSessions.allSatisfy({ $0.id != receipt.target.sessionID }),
              runtimeStore.runtime(for: receipt.target.sessionID)?.lifecycle.isRunning != true,
              windowRegistry.owner(of: receipt.target.sessionID).map({ $0 == currentWindowID }) ?? true,
              workerParentMatches(plan) else {
            return .reject("Der ursprüngliche Workerstart ist ersetzt oder ungeklärt; kein weiterer Start.")
        }
        return .ready
    }
}
