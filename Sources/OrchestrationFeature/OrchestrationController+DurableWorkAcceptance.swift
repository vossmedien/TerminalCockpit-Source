import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Reuses the complete stored obligation graph; this read never verifies work or changes a Goal.
    func persistedInstructionWorkAcceptance(_ record: NativeInstructionRecord) async throws -> Bool {
        guard didLoad else { throw OrchestrationError.stale }
        let expected = state
        guard Self.instructionWorkIsAccepted(record, state: expected) else { return false }
        let stored = try await persistence.loadOrchestration()
        guard didLoad, Self.sameInstructionWorkScope(record, expected, stored),
              Self.sameInstructionWorkScope(record, expected, state) else { throw OrchestrationError.stale }
        return Self.instructionWorkIsAccepted(record, state: stored)
    }

    /// An unrelated project's update must not delay this parent's already observed acceptance.
    func instructionWorkAcceptanceIsCurrent(_ record: NativeInstructionRecord, observed: OrchestrationState) -> Bool {
        didLoad && Self.sameInstructionWorkScope(record, observed, state)
    }
}

extension OrchestrationController {
    static func instructionWorkIsAccepted(_ record: NativeInstructionRecord, state: OrchestrationState) -> Bool {
        let receipt = record.receipt
        guard [.resultSubmitted, .verified].contains(receipt.phase), let draft = record.workDraft,
              let parent = state.tasks.first(where: { $0.id == draft.parentTaskID && !$0.isArchived }),
              let package = state.workPackages.first(where: { $0.id == draft.workPackageID }),
              WorkResultPackageProjection.matchesContract(package, draft: draft), package.status == .verified,
              let result = package.resultPackage, result.nativeStatus == .completed,
              result.answerCoverage == .explicitFinal || result.answerCoverage == .legacyUnphased,
              WorkResultPackageReferences.matchesCurrentContract(result, package: package),
              result.source.workPackageID == package.id, result.source.workPackageRevision <= package.revision,
              result.source.receiptID == receipt.receiptID, result.source.intentID == receipt.intentID,
              result.source.target == receipt.target, result.source.threadID == receipt.observedThreadID,
              result.source.turnID == receipt.nativeTurnID,
              package.owner.accountID == receipt.target.accountID,
              package.owner.projectID == receipt.target.projectID,
              package.owner.sessionID == receipt.target.sessionID,
              package.owner.threadID == receipt.observedThreadID else { return false }
        let goal = parent.source.goal.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (goal.isEmpty ? package.title : goal) == draft.taskInstruction else { return false }
        return OrchestrationWorkPackageAcceptance(
            parentTaskID: draft.parentTaskID, packages: state.workPackages, decisions: state.journal,
        ).isAccepted
    }

    private static func sameInstructionWorkScope(
        _ record: NativeInstructionRecord, _ first: OrchestrationState, _ second: OrchestrationState,
    ) -> Bool {
        guard let parent = record.workDraft?.parentTaskID else { return false }
        guard first.tasks.first(where: { $0.id == parent }) == second.tasks.first(where: { $0.id == parent })
        else { return false }
        let firstDecisions = first.journal.filter { $0.taskID == parent && $0.independentWork != nil }
        let secondDecisions = second.journal.filter { $0.taskID == parent && $0.independentWork != nil }
        return firstDecisions == secondDecisions
            && OrchestrationWorkPackageAcceptance.relatedPackages(
                for: parent, in: first.workPackages, decisions: firstDecisions,
            ) == OrchestrationWorkPackageAcceptance.relatedPackages(
                for: parent, in: second.workPackages, decisions: secondDecisions,
            )
    }
}
