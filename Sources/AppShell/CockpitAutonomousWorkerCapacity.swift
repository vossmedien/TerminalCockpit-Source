import CoreDomain
import Foundation

struct CockpitWorkerCapacityFailure: LocalizedError, Equatable {
    let globalOccupied: Int
    let globalLimit: Int
    let parentOccupied: Int

    var errorDescription: String? {
        String(
            localized: "Worker-Kapazität: insgesamt \(globalOccupied)/\(globalLimit), Session \(parentOccupied).",
            bundle: .main,
        )
    }
}

extension CockpitRootView {
    static func reservesAutonomousWorkerCapacity(
        _ receipt: NativeInstructionReceipt, excluding intentID: String, reported: Bool, running: Bool,
    ) -> Bool {
        guard receipt.launchPlan != nil, receipt.authorizationScope != ProjectLeadAssignment.instructionScope,
              receipt.intentID != intentID, !reported,
              ![.rejected, .failed, .resultSubmitted, .verified].contains(receipt.phase) else { return false }
        // A bound launch and an unknown input acknowledgement are separate facts. A stopped
        // bound worker no longer consumes a process slot; its receipt still forbids replay.
        return running || receipt.launchState != .bound
    }

    /// A planned launch writes until its receipt ends; an unknown launch keeps its files (no replay).
    static func journalWriterClaims(
        _ records: some Sequence<NativeInstructionRecord>, project: UUID, excluding intentID: String,
    ) -> [WorkerAdmission.Running] {
        records.compactMap { record in
            let receipt = record.receipt
            guard receipt.intentID != intentID, receipt.launchPlan != nil,
                  receipt.target.projectID.rawValue == project,
                  ![.rejected, .failed, .resultSubmitted, .verified].contains(receipt.phase),
                  receipt.phase != .accepted || receipt.launchState != .bound else { return nil }
            return .init(
                delegationID: receipt.intentID,
                ownedFiles: record.workDraft?.writeBoundaries ?? receipt.launchPlan?.ownedFiles ?? [],
            )
        }
    }

    static func requireAvailableWorkerCapacity(
        globalOccupied: Int, globalLimit: Int?, parentOccupied: Int,
    ) throws {
        guard let globalLimit else { return }
        guard globalOccupied < globalLimit else {
            throw CockpitWorkerCapacityFailure(
                globalOccupied: globalOccupied, globalLimit: globalLimit, parentOccupied: parentOccupied,
            )
        }
    }

    /// The saving mode's bound is measured, not fixed (K1, SPAR-AC-6); the everyday mode keeps its
    /// unlimited behaviour. The disk measurement uses the parent session's own working directory.
    func requireSavingModeWorkerCapacity(parent: SessionID, occupied: Int) throws {
        guard orchestration?.state.settings.effectiveSpendingMode == .saving else { return }
        try requireMeasuredWorkerCapacity(
            workingDirectory: workspaceSessions.first { $0.id == parent }?.path, occupied: occupied,
        )
    }
}
