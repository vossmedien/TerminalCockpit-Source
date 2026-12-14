import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// Uses the existing queue tick and reconciliation throttle; observes accepted work only.
    func reconcileWorkPackageResults(now: Date = Date()) {
        guard isPrimaryWindow, didBootstrapWorkspace, !CockpitRunningSessionMemory.isTerminating else { return }
        let journal = NativeInstructionJournal.shared
        guard let state = orchestration?.state else { return }
        let candidates = Self.workResultIntentIDs(state).filter { intentID in
            !journal.reconciling.contains(intentID)
                && now.timeIntervalSince(journal.lastReconciled[intentID] ?? .distantPast) >= 30
        }.sorted {
            let first = journal.lastReconciled[$0] ?? .distantPast
            let second = journal.lastReconciled[$1] ?? .distantPast
            return first == second ? $0 < $1 : first < second
        }
        for intentID in candidates.prefix(4) {
            journal.reconciling.insert(intentID)
            journal.lastReconciled[intentID] = now
            Task {
                defer { journal.reconciling.remove(intentID) }
                guard let current = try? await journal.lookup(intentID),
                      [.accepted, .resultSubmitted].contains(current.receipt.phase),
                      workResultRecordIsPending(current),
                      await bindScheduledInstructionWork(current) != nil else { return }
                await reconcileWorkPackageResult(current)
            }
        }
    }

    /// Persistent obligations select receipts; the last 200 cached receipts are only a projection.
    static func workResultIntentIDs(_ state: OrchestrationState) -> Set<String> {
        var intents = Set<String>(), autonomousPackages = Set<OrchestrationWorkPackageID>()
        for decision in state.journal {
            guard let intent = decision.independentWork else { continue }
            autonomousPackages.insert(intent.workPackageID)
            let package = state.workPackages.first { $0.id == intent.workPackageID }
            guard [.unknown, .goalConfirmed].contains(intent.state),
                  package?.resultPackage == nil,
                  ![.failed, .cancelled, .integrated, .verified].contains(package?.status ?? .planned) else { continue }
            intents.insert("worker-handoff:" + intent.handoffID)
        }
        for package in state.workPackages where !autonomousPackages.contains(package.id) {
            guard package.resultPackage == nil,
                  ![.failed, .cancelled, .integrated, .verified].contains(package.status) else { continue }
            intents.insert(WorkPackageInstruction.intentID(package.id))
        }
        return intents
    }

    private func workResultRecordIsPending(_ record: NativeInstructionRecord) -> Bool {
        let package = orchestration?.state.workPackages.first { $0.id == record.workDraft?.workPackageID }
        guard package?.resultPackage == nil,
              ![.failed, .cancelled, .integrated, .verified].contains(package?.status ?? .planned) else { return false }
        return autonomousWorkDecision(record) != nil
            || (package != nil && record.receipt.authorizationScope == WorkPackageInstruction.authorizationScope)
    }

    private func reconcileWorkPackageResult(_ record: NativeInstructionRecord) async {
        guard let controller = orchestration, let packageID = record.workDraft?.workPackageID else { return }
        let previous = controller.state.workPackages.first { $0.id == packageID }
        if case let .failed(reason) = await scheduledNativeResult(record.receipt) {
            await controller.recordWorkPackageDispatchFailure(record, reason: reason)
        }
        guard let decision = autonomousWorkDecision(record),
              let updated = controller.state.workPackages.first(where: { $0.id == packageID }),
              updated.revision != previous?.revision else { return }
        // A newly persisted result/failure wakes the existing owner assessment; it grants no action.
        controller.enqueueInformationAssessment(sessionIDs: [
            decision.target.sessionID,
            record.receipt.target.sessionID,
        ])
    }
}
