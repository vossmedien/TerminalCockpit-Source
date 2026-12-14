import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Materializes a package whose immutable specification was claimed before a new CLI had a thread.
    /// It only accepts native acceptance evidence and never queues, resumes, or evaluates the session.
    @discardableResult
    func registerAcceptedInstructionWork(
        _ record: NativeInstructionRecord,
        context: OrchestrationSessionContext,
    ) async -> OrchestrationWorkPackage? {
        guard let draft = record.workDraft,
              acceptsWork(record.receipt),
              binds(record.receipt, to: context),
              validPayload(record.text),
              (try? draft.validate()) != nil
        else { return rejectedInstructionWork() }

        if let package = state.workPackages.first(where: { $0.id == draft.workPackageID }) {
            guard compatible(package, with: draft, owner: context.identity),
                  compatibleTask(for: draft, context: context)
            else { return rejectedInstructionWork() }
            contexts[context.identity] = context
            return package
        }

        guard state.tasks.first(where: { $0.id == draft.parentTaskID }) == nil else {
            return rejectedInstructionWork()
        }
        let original = state
        let task = instructionTask(draft, context: context)
        let package = instructionPackage(
            draft, owner: context.identity, model: context.model,
        )
        if !state.settings.selectedSessions.contains(context.identity) {
            state.settings.selectedSessions.append(context.identity)
        }
        state.tasks.append(task)
        state.workPackages.append(package)
        guard (try? state.bounded()) != nil else {
            state = original
            return rejectedInstructionWork()
        }
        do {
            try await persist()
            contexts[context.identity] = context
            return package
        } catch {
            restoreAfterFailedSave(original)
            fail(error)
            return nil
        }
    }
}

private extension OrchestrationController {
    func acceptsWork(_ receipt: NativeInstructionReceipt) -> Bool {
        [.accepted, .resultSubmitted, .verified].contains(receipt.phase)
            && receipt.observedThreadID != nil && receipt.nativeTurnID != nil
    }

    func binds(_ receipt: NativeInstructionReceipt, to context: OrchestrationSessionContext) -> Bool {
        let identity = context.identity
        return receipt.target.projectID == identity.projectID
            && receipt.target.accountID == identity.accountID
            && receipt.target.sessionID == identity.sessionID
            && receipt.observedThreadID == identity.threadID
            && (receipt.target.threadID == nil || receipt.target.threadID == identity.threadID)
    }

    func validPayload(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= NativeInstructionRecord.maximumTextBytes
    }

    func compatibleTask(
        for draft: NativeInstructionWorkDraft,
        context: OrchestrationSessionContext,
    ) -> Bool {
        guard let task = state.tasks.first(where: { $0.id == draft.parentTaskID }) else { return false }
        return !task.isArchived && task.responsibleSession == context.identity
            && task.source.kind == .explicitInstruction && task.source.goal == draft.taskInstruction
            && task.projectReferences == [context.workingDirectory.path]
            && task.snapshot.completionCriteria == draft.acceptanceCriteria
    }

    func compatible(
        _ package: OrchestrationWorkPackage,
        with draft: NativeInstructionWorkDraft,
        owner: OrchestrationSessionIdentity,
    ) -> Bool {
        package.parentTaskID == draft.parentTaskID && package.owner == owner
            && package.title == draft.title && package.sourceReferences == draft.sourceReferences
            && package.writeBoundaries == draft.writeBoundaries && package.dependencies == draft.dependencies
            && package.acceptanceCriteria == draft.acceptanceCriteria && package.expectedReturn == draft.expectedReturn
    }

    func instructionTask(
        _ draft: NativeInstructionWorkDraft,
        context: OrchestrationSessionContext,
    ) -> OrchestrationTask {
        OrchestrationTask(
            id: draft.parentTaskID,
            source: .init(
                kind: .explicitInstruction,
                reference: "native-instruction",
                goal: draft.taskInstruction,
            ),
            projectReferences: [context.workingDirectory.path], responsibleSession: context.identity,
            involvedSessions: [context.identity],
            snapshot: .init(revision: 0, completionCriteria: draft.acceptanceCriteria, capturedAt: Date()),
            modelStrategy: .init(kind: .automatic, selection: context.model),
        )
    }

    func instructionPackage(
        _ draft: NativeInstructionWorkDraft,
        owner: OrchestrationSessionIdentity,
        model: OrchestrationModelSelection?,
    ) -> OrchestrationWorkPackage {
        OrchestrationWorkPackage(
            id: draft.workPackageID, parentTaskID: draft.parentTaskID, owner: owner,
            title: draft.title, sourceReferences: draft.sourceReferences,
            writeBoundaries: draft.writeBoundaries, dependencies: draft.dependencies,
            acceptanceCriteria: draft.acceptanceCriteria, expectedReturn: draft.expectedReturn,
            status: .working,
            modelStrategy: .init(kind: .automatic, selection: model),
        )
    }

    func rejectedInstructionWork() -> OrchestrationWorkPackage? {
        notice = String(localized: "Der gespeicherte Arbeitsauftrag passt nicht zur nativen Annahme.", bundle: .main)
        return nil
    }
}
