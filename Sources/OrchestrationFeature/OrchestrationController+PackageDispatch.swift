import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Records native acceptance for an existing manual package. Never sends or resumes work.
    @discardableResult
    func recordAcceptedWorkPackageDispatch(
        _ record: NativeInstructionRecord, context: OrchestrationSessionContext,
    ) async -> OrchestrationWorkPackage? {
        let receipt = record.receipt
        guard let draft = record.workDraft,
              receipt.authorizationScope == WorkPackageInstruction.authorizationScope,
              receipt.intentID == WorkPackageInstruction.intentID(draft.workPackageID),
              receipt.authorizationID == receipt.intentID,
              [.accepted, .resultSubmitted, .verified].contains(receipt.phase),
              let turnID = receipt.nativeTurnID, !(receipt.baselineTurnIDs ?? []).contains(turnID),
              receipt.observedThreadID == context.identity.threadID,
              receipt.target.threadID == context.identity.threadID,
              receipt.target.accountID == context.identity.accountID,
              receipt.target.sessionID == context.identity.sessionID,
              receipt.target.projectID == context.identity.projectID,
              let index = state.workPackages.firstIndex(where: { $0.id == draft.workPackageID }),
              state.workPackages[index].owner == context.identity,
              state.workPackages[index].parentTaskID == draft.parentTaskID else { return nil }
        guard state.workPackages[index].status == .planned else { return state.workPackages[index] }
        guard let task = state.tasks.first(where: { $0.id == draft.parentTaskID }),
              let instruction = try? WorkPackageInstruction(
                  package: state.workPackages[index],
                  task: task,
                  context: context,
              ),
              instruction.draft == draft, instruction.text == record.text,
              state.workPackages[index].revision < Int.max else { return nil }
        let original = state
        state.workPackages[index].status = .working
        state.workPackages[index].statusReason = "Native Annahme belegt; Ergebnis und fachliche Abnahme offen."
        state.workPackages[index].revision += 1
        state.workPackages[index].updatedAt = receipt.updatedAt
        do {
            try await persist()
            return state.workPackages.first { $0.id == draft.workPackageID }
        } catch {
            restoreAfterFailedSave(original)
            fail(error)
            return nil
        }
    }

    /// Records a failed/interrupted exact-turn observation supplied by the existing result reader.
    func recordWorkPackageDispatchFailure(_ record: NativeInstructionRecord, reason: String) async {
        guard acceptsFailedWorkRecord(record),
              record.receipt.phase == .accepted, record.receipt.nativeTurnID != nil,
              let id = record.workDraft?.workPackageID,
              let index = state.workPackages.firstIndex(where: { $0.id == id }),
              state.workPackages[index].owner.accountID == record.receipt.target.accountID,
              state.workPackages[index].owner.sessionID == record.receipt.target.sessionID,
              state.workPackages[index].owner.projectID == record.receipt.target.projectID,
              state.workPackages[index].owner.threadID == record.receipt.observedThreadID,
              [.planned, .working, .waiting, .unknown].contains(state.workPackages[index].status),
              state.workPackages[index].revision < Int.max else { return }
        let original = state
        state.workPackages[index].status = .failed
        state.workPackages[index].statusReason = String(reason.prefix(2000))
        state.workPackages[index].updatedAt = Date()
        state.workPackages[index].revision += 1
        do { try await persist() } catch { restoreAfterFailedSave(original); fail(error) }
    }

    private func acceptsFailedWorkRecord(_ record: NativeInstructionRecord) -> Bool {
        let receipt = record.receipt
        guard let draft = record.workDraft else { return false }
        if receipt.authorizationScope == WorkPackageInstruction.authorizationScope {
            return receipt.intentID == WorkPackageInstruction.intentID(draft.workPackageID)
        }
        guard receipt.authorizationScope == "autonomous-worker", receipt.authorizationID == receipt.intentID,
              let decision = state.journal.first(where: {
                  guard let intent = $0.independentWork else { return false }
                  return receipt.intentID == "worker-handoff:" + intent.handoffID
              }), let intent = decision.independentWork, intent.state != .cancelled,
              let accepted = intent.receipt?.nativeInstruction,
              accepted.receiptID == receipt.receiptID, accepted.target == receipt.target,
              accepted.payloadDigest == receipt.payloadDigest,
              accepted.observedThreadID == receipt.observedThreadID, accepted.nativeTurnID == receipt.nativeTurnID
        else { return false }
        return receipt.intentID == "worker-handoff:" + intent.handoffID
            && receipt.launchPlan?.decisionID == decision.actionID
            && draft.parentTaskID == intent.ownerTaskID && draft.workPackageID == intent.workPackageID
            && draft.taskInstruction == intent.work.goal && draft.sourceReferences == intent.work.sources
            && draft.writeBoundaries == intent.work.contract.ownedFiles
            && draft.acceptanceCriteria == intent.work.contract.acceptanceCriteria
            && draft.expectedReturn == intent.work.expectedReturn
    }
}
