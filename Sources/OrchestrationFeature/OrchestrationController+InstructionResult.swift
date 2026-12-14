import CodexAPI
import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Persists supplied native output with its existing package. No native read, evaluation, or verification.
    @discardableResult
    func recordAcceptedInstructionResult(
        _ record: NativeInstructionRecord, result: CodexNativeTurnResult,
    ) async -> OrchestrationWorkPackage? {
        guard let draft = record.workDraft,
              let parent = state.tasks.first(where: { $0.id == draft.parentTaskID }),
              currentTaskInstruction(parent, packageTitle: draft.title) == draft.taskInstruction,
              let id = record.workDraft?.workPackageID,
              let index = state.workPackages.firstIndex(where: { $0.id == id }),
              result.lookup == .found, result.status == .completed, result.answerCoverage != .none,
              result.answer?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return nil }
        let old = state.workPackages[index]
        var updated = old
        appendNativeResultEvidence(to: &updated, result: result, record: record)
        guard let projection = try? WorkResultPackageProjection.project(
            package: updated, record: record, result: result,
        ), let projected = try? WorkResultPackageReferences.preservingOriginalSource(
            projection, previous: old.resultPackage,
        ) else { return nil }
        if let previous = old.resultPackage, sameResult(previous, projected) {
            return old
        }
        guard old.revision < Int.max else { return nil }
        let original = state
        updated.resultPackage = projected
        if [.planned, .working, .waiting, .unknown].contains(old.status) {
            updated.status = .resultSubmitted
            updated.statusReason = "Native Antwort vorgelegt; fachliche Abnahme offen."
        }
        updated.updatedAt = result.observedAt
        updated.revision += 1
        state.workPackages[index] = updated
        guard (try? state.bounded()) != nil else { state = original; return nil }
        do {
            try await persist()
            guard let saved = state.workPackages.first(where: { $0.id == id }),
                  saved.resultPackage == projected else { return nil }
            wakeIndependentWorkParents(for: saved)
            return saved
        } catch {
            restoreAfterFailedSave(original)
            fail(error)
            return nil
        }
    }
}

private extension OrchestrationController {
    func wakeIndependentWorkParents(for package: OrchestrationWorkPackage) {
        let parents = Set(state.journal.compactMap { decision -> OrchestrationTaskID? in
            guard let intent = decision.independentWork,
                  intent.workPackageID == package.id, package.parentTaskID == intent.ownerTaskID,
                  returnedIndependentWorkPackage(intent) != nil,
                  let task = state.tasks.first(where: { $0.id == decision.taskID && !$0.isArchived }),
                  task.responsibleSession == decision.target,
                  state.settings.selectedSessions.contains(decision.target)
            else { return nil }
            return task.id
        })
        guard !parents.isEmpty else { return }
        for parent in parents {
            enqueue(parent)
        }
        scheduleEvaluation()
    }

    func currentTaskInstruction(_ task: OrchestrationTask, packageTitle: String) -> String {
        let goal = task.source.goal.trimmingCharacters(in: .whitespacesAndNewlines)
        return goal.isEmpty ? packageTitle : goal
    }

    func sameResult(_ previous: WorkResultPackage, _ next: WorkResultPackage) -> Bool {
        previous.source.receiptID == next.source.receiptID && previous.source.intentID == next.source.intentID
            && previous.source.target == next.source.target && previous.source.threadID == next.source.threadID
            && previous.source.turnID == next.source.turnID && previous.nativeStatus == next.nativeStatus
            && previous.answerCoverage == next.answerCoverage && previous.answerExcerpt == next.answerExcerpt
            && previous.answerIsClipped == next.answerIsClipped && previous.sourceReferences == next.sourceReferences
            && previous.artifacts == next.artifacts && previous.referencesAreClipped == next.referencesAreClipped
            && previous.source.semanticContractDigest == next.source.semanticContractDigest
    }

    func appendNativeResultEvidence(
        to package: inout OrchestrationWorkPackage, result: CodexNativeTurnResult, record: NativeInstructionRecord,
    ) {
        let reference = "native-turn:" + record.receipt.target.accountID.rawValue.uuidString
            + "|" + result.threadID + "|" + result.turnID
        guard reference.count <= 1000, package.evidence.count < 24,
              !package.evidence.contains(where: { $0.reference == reference }) else { return }
        package.evidence.append(.init(reference: reference, recordedAt: result.observedAt))
    }
}
